// Term: a terminal emulator for iOS in the manner of Android's Termux -- the screen, two rows of extra keys, sessions
// in a drawer from the left edge, pinch to size the text. libvterm (vterm/, MIT) keeps the screen; a pseudo-terminal
// runs the shell; this file draws the cells with Core Text and turns touches and keys into the terminal's input.
// For an iOS that lets an application start programs (the K40 port: no sandbox applied; the shell is the package
// manager's, /var/jb). One file, no Swift: built with any clang that targets iOS (build.sh).
#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>
#include "vterm.h"

#define SCROLLBACK_MAX 3000
#define FONT_MIN 7.0
#define FONT_MAX 30.0

static NSString *const kFontSizeKey = @"FontSize";

// ------------------------------------------------------------------------------------------------ colours (Termux's)

static const uint8_t kPalette[16][3] = {
	{ 0x00, 0x00, 0x00 }, { 0xcd, 0x00, 0x00 }, { 0x00, 0xcd, 0x00 }, { 0xcd, 0xcd, 0x00 },
	{ 0x64, 0x95, 0xed }, { 0xcd, 0x00, 0xcd }, { 0x00, 0xcd, 0xcd }, { 0xe5, 0xe5, 0xe5 },
	{ 0x7f, 0x7f, 0x7f }, { 0xff, 0x00, 0x00 }, { 0x00, 0xff, 0x00 }, { 0xff, 0xff, 0x00 },
	{ 0x5c, 0x5c, 0xff }, { 0xff, 0x00, 0xff }, { 0x00, 0xff, 0xff }, { 0xff, 0xff, 0xff },
};

// ------------------------------------------------------------------------------------------------ a session

@class TermSession;

@protocol TermSessionDelegate <NSObject>
- (void)sessionChanged:(TermSession *)session;
- (void)session:(TermSession *)session damagedRowsFrom:(int)a to:(int)b;
- (void)sessionEnded:(TermSession *)session;
@end

// a line pushed off the top, kept for scrolling back
@interface TermLine : NSObject {
@public
	VTermScreenCell *cells;
	int cols;
}
@end

@implementation TermLine
- (void)dealloc
{
	free(cells);
}
@end

@interface TermSession : NSObject {
@public
	VTerm *vt;
	VTermScreen *screen;
	int rows, cols;
	int masterFD;
	pid_t pid;
	VTermPos cursor;
	BOOL cursorVisible, ended, altScreen;
}
@property (weak) id<TermSessionDelegate> delegate;
@property (copy) NSString *title;
@property (strong) NSMutableArray<TermLine *> *scrollback;
@property (assign) NSInteger number;
- (instancetype)initWithRows:(int)r cols:(int)c number:(NSInteger)n;
- (void)resizeRows:(int)r cols:(int)c;
- (void)sendKey:(VTermKey)key mod:(VTermModifier)mod;
- (void)sendChar:(uint32_t)c mod:(VTermModifier)mod;
- (void)sendText:(NSString *)text;
- (void)paste:(NSString *)text;
- (void)close;
@end

static int
damage_cb(VTermRect rect, void *user)
{
	TermSession *s = (__bridge TermSession *)user;

	[s.delegate session:s damagedRowsFrom:rect.start_row to:rect.end_row];
	return 1;
}

static int
movecursor_cb(VTermPos pos, VTermPos old, int visible, void *user)
{
	TermSession *s = (__bridge TermSession *)user;

	s->cursor = pos;
	s->cursorVisible = visible;
	[s.delegate session:s damagedRowsFrom:old.row to:old.row + 1];
	[s.delegate session:s damagedRowsFrom:pos.row to:pos.row + 1];
	return 1;
}

static int
settermprop_cb(VTermProp prop, VTermValue *val, void *user)
{
	TermSession *s = (__bridge TermSession *)user;

	switch (prop) {
	case VTERM_PROP_TITLE:
		s.title = [[NSString alloc] initWithBytes:val->string.str length:val->string.len encoding:NSUTF8StringEncoding];
		break;
	case VTERM_PROP_CURSORVISIBLE:
		s->cursorVisible = val->boolean;
		break;
	case VTERM_PROP_ALTSCREEN:
		s->altScreen = val->boolean;
		break;
	default:
		break;
	}
	[s.delegate sessionChanged:s];
	return 1;
}

static int
bell_cb(void *user)
{
	(void)user;
	static UIImpactFeedbackGenerator *haptic;

	if (haptic == nil) {
		haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
	}
	[haptic impactOccurred];
	return 1;
}

static int
sb_pushline_cb(int cols, const VTermScreenCell *cells, void *user)
{
	TermSession *s = (__bridge TermSession *)user;
	TermLine *line = [TermLine new];

	line->cols = cols;
	line->cells = malloc(sizeof(VTermScreenCell) * (size_t)cols);
	memcpy(line->cells, cells, sizeof(VTermScreenCell) * (size_t)cols);
	[s.scrollback addObject:line];
	if (s.scrollback.count > SCROLLBACK_MAX) {
		[s.scrollback removeObjectsInRange:NSMakeRange(0, s.scrollback.count - SCROLLBACK_MAX)];
	}
	return 1;
}

static int
sb_popline_cb(int cols, VTermScreenCell *cells, void *user)
{
	TermSession *s = (__bridge TermSession *)user;
	TermLine *line = s.scrollback.lastObject;

	if (line == nil) {
		return 0;
	}
	for (int i = 0; i < cols; i++) {
		if (i < line->cols) {
			cells[i] = line->cells[i];
		} else {
			memset(&cells[i], 0, sizeof(cells[i]));
			cells[i].width = 1;
		}
	}
	[s.scrollback removeLastObject];
	return 1;
}

static const VTermScreenCallbacks screen_cbs = {
	.damage = damage_cb,
	.movecursor = movecursor_cb,
	.settermprop = settermprop_cb,
	.bell = bell_cb,
	.sb_pushline = sb_pushline_cb,
	.sb_popline = sb_popline_cb,
};

static void
output_cb(const char *bytes, size_t len, void *user)
{
	TermSession *s = (__bridge TermSession *)user;

	while (len > 0 && s->masterFD >= 0) {
		ssize_t n = write(s->masterFD, bytes, len);

		if (n < 0) {
			if (errno == EINTR || errno == EAGAIN) {
				continue;
			}
			break;
		}
		bytes += n, len -= (size_t)n;
	}
}

// the shell: the package manager's login shell wrapper if there is one (it starts bash with a locale this iOS has),
// else its bash, else the system's sh
static const char *
shell_path(void)
{
	static const char *const candidates[] = {
		"/var/jb/usr/bin/hakios-shell", "/var/jb/usr/bin/bash", "/var/jb/bin/bash", "/var/jb/bin/sh", "/bin/sh",
	};

	for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
		if (access(candidates[i], X_OK) == 0) {
			return candidates[i];
		}
	}
	return "/bin/sh";
}

@implementation TermSession {
	dispatch_source_t _readSource, _procSource;
}

- (instancetype)initWithRows:(int)r cols:(int)c number:(NSInteger)n
{
	if ((self = [super init]) == nil) {
		return nil;
	}
	rows = r, cols = c;
	_number = n;
	_scrollback = [NSMutableArray array];
	_title = [NSString stringWithFormat:@"Session %ld", (long)n];
	masterFD = -1;
	cursorVisible = YES;
	vt = vterm_new(rows, cols);
	vterm_set_utf8(vt, 1);
	vterm_output_set_callback(vt, output_cb, (__bridge void *)self);
	VTermState *state = vterm_obtain_state(vt);
	VTermColor fg, bg;

	vterm_color_rgb(&fg, 0xff, 0xff, 0xff);
	vterm_color_rgb(&bg, 0x00, 0x00, 0x00);
	vterm_state_set_default_colors(state, &fg, &bg);
	for (int i = 0; i < 16; i++) {
		VTermColor col;

		vterm_color_rgb(&col, kPalette[i][0], kPalette[i][1], kPalette[i][2]);
		vterm_state_set_palette_color(state, i, &col);
	}
	screen = vterm_obtain_screen(vt);
	vterm_screen_set_callbacks(screen, &screen_cbs, (__bridge void *)self);
	vterm_screen_enable_altscreen(screen, 1);
	vterm_screen_set_damage_merge(screen, VTERM_DAMAGE_SCROLL);
	vterm_screen_reset(screen, 1);
	[self start];
	return self;
}

- (void)start
{
	struct winsize ws = { .ws_row = (unsigned short)rows, .ws_col = (unsigned short)cols };
	const char *shell = shell_path();
	struct passwd *pw = getpwuid(getuid());
	NSString *home = pw != NULL && pw->pw_dir != NULL ? @(pw->pw_dir) : NSHomeDirectory();
	NSString *user = pw != NULL && pw->pw_name != NULL ? @(pw->pw_name) : @"mobile";
	NSArray<NSString *> *env = @[
		@"TERM=xterm-256color", @"COLORTERM=truecolor", @"LANG=C", @"LC_CTYPE=UTF-8",
		[@"HOME=" stringByAppendingString:home], [@"USER=" stringByAppendingString:user],
		[@"LOGNAME=" stringByAppendingString:user], [NSString stringWithFormat:@"SHELL=%s", shell],
		@"PATH=/var/jb/usr/local/sbin:/var/jb/usr/local/bin:/var/jb/usr/sbin:/var/jb/usr/bin:/var/jb/sbin:/var/jb/bin:"
		 "/usr/sbin:/usr/bin:/sbin:/bin",
		@"TMPDIR=/var/tmp", @"TERM_PROGRAM=Term",
	];
	// (everything the child needs is made before fork: after it, only exec)
	char **envp = calloc(env.count + 1, sizeof(char *));
	for (NSUInteger i = 0; i < env.count; i++) {
		envp[i] = strdup(env[i].UTF8String);
	}
	const char *base = strrchr(shell, '/') ? strrchr(shell, '/') + 1 : shell;
	char *argv0 = NULL;

	asprintf(&argv0, "-%s", base);          /* (a login shell, as login starts it) */
	char *const argv[] = { argv0, NULL };
	const char *dir = home.fileSystemRepresentation;
	int fd = -1;

	pid = forkpty(&fd, NULL, NULL, &ws);
	if (pid == 0) {
		(void)chdir(dir);
		execve(shell, argv, envp);
		_exit(127);
	}
	for (NSUInteger i = 0; i < env.count; i++) {
		free(envp[i]);
	}
	free(envp);
	free(argv0);
	if (pid < 0) {
		[self feed:[NSString stringWithFormat:@"\r\nTerm: forkpty failed: %s\r\n", strerror(errno)]];
		ended = YES;
		return;
	}
	masterFD = fd;
	fcntl(masterFD, F_SETFL, fcntl(masterFD, F_GETFL) | O_NONBLOCK);
	__weak TermSession *weakSelf = self;

	_readSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)masterFD, 0, dispatch_get_main_queue());
	dispatch_source_set_event_handler(_readSource, ^{
		TermSession *s = weakSelf;
		char buf[16384];

		if (s == nil || s->masterFD < 0) {
			return;
		}
		for (;;) {
			ssize_t n = read(s->masterFD, buf, sizeof(buf));

			if (n > 0) {
				vterm_input_write(s->vt, buf, (size_t)n);
				continue;
			}
			if (n == 0 || (errno != EAGAIN && errno != EINTR)) {
				dispatch_source_cancel(s->_readSource);
			}
			break;
		}
		vterm_screen_flush_damage(s->screen);
	});
	dispatch_resume(_readSource);
	_procSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT,
	    dispatch_get_main_queue());
	dispatch_source_set_event_handler(_procSource, ^{
		TermSession *s = weakSelf;
		int status = 0;

		if (s == nil) {
			return;
		}
		waitpid(s->pid, &status, WNOHANG);
		s->ended = YES;
		[s feed:[NSString stringWithFormat:@"\r\n[the shell ended (%d): Return starts it again]\r\n",
		    WIFEXITED(status) ? WEXITSTATUS(status) : -WTERMSIG(status)]];
		dispatch_source_cancel(s->_procSource);
		[s.delegate sessionEnded:s];
	});
	dispatch_resume(_procSource);
}

// text into the screen as if the program had written it
- (void)feed:(NSString *)text
{
	const char *u = text.UTF8String;

	vterm_input_write(vt, u, strlen(u));
	vterm_screen_flush_damage(screen);
}

- (void)restart
{
	if (_readSource != nil) {
		dispatch_source_cancel(_readSource);
		_readSource = nil;
	}
	if (masterFD >= 0) {
		close(masterFD);
		masterFD = -1;
	}
	ended = NO;
	[self start];
}

- (void)resizeRows:(int)r cols:(int)c
{
	if (r < 2 || c < 10 || (r == rows && c == cols)) {
		return;
	}
	rows = r, cols = c;
	vterm_set_size(vt, rows, cols);
	vterm_screen_flush_damage(screen);
	if (masterFD >= 0) {
		struct winsize ws = { .ws_row = (unsigned short)rows, .ws_col = (unsigned short)cols };

		ioctl(masterFD, TIOCSWINSZ, &ws);
	}
}

- (void)sendKey:(VTermKey)key mod:(VTermModifier)mod
{
	if (ended && key == VTERM_KEY_ENTER) {
		[self restart];
		return;
	}
	vterm_keyboard_key(vt, key, mod);
}

- (void)sendChar:(uint32_t)c mod:(VTermModifier)mod
{
	if (ended) {
		if (c == '\r' || c == '\n') {
			[self restart];
		}
		return;
	}
	if (c == '\n' || c == '\r') {
		vterm_keyboard_key(vt, VTERM_KEY_ENTER, mod);
	} else {
		vterm_keyboard_unichar(vt, c, mod);
	}
}

- (void)sendText:(NSString *)text
{
	NSData *u32 = [text dataUsingEncoding:NSUTF32LittleEndianStringEncoding];
	const uint32_t *cp = u32.bytes;

	for (NSUInteger i = 0; i < u32.length / 4; i++) {
		[self sendChar:cp[i] mod:VTERM_MOD_NONE];
	}
}

- (void)paste:(NSString *)text
{
	if (ended || text.length == 0) {
		return;
	}
	vterm_keyboard_start_paste(vt);
	NSString *t = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\r"];
	t = [t stringByReplacingOccurrencesOfString:@"\n" withString:@"\r"];
	const char *u = t.UTF8String;

	output_cb(u, strlen(u), (__bridge void *)self);
	vterm_keyboard_end_paste(vt);
}

- (void)close
{
	if (pid > 0 && !ended) {
		kill(pid, SIGHUP);
	}
	if (_readSource != nil) {
		dispatch_source_cancel(_readSource);
	}
	if (masterFD >= 0) {
		close(masterFD);
		masterFD = -1;
	}
}

- (void)dealloc
{
	[self close];
	vterm_free(vt);
}

@end

// ------------------------------------------------------------------------------------------------ the screen

@interface TermView : UIView <UIKeyInput>
@property (strong, nonatomic) TermSession *session;
@property (strong) UIFont *font;
@property (assign) CGFloat cellWidth, cellHeight, ascent;
@property (assign) CGFloat asciiAdvance;                // the font's own advance: cellWidth minus it is the kern
@property (strong) UIFont *boldFont;
- (void)invalidateRowsFrom:(int)a to:(int)b;
@property (assign) NSInteger scrollOffset;              // lines scrolled back (0: the live screen)
// how much of the view the rows use: the view itself never changes size for the keyboard (UIKit stretched its picture
// while a size change was animated -- with the drawer's slide even when told not to), only how many rows there are
@property (assign, nonatomic) CGFloat visibleHeight;
@property (assign) BOOL ctrlSticky, altSticky;
@property (strong) UIView *accessory;
@property (copy) void (^onModifierChange)(void);
- (void)setFontSize:(CGFloat)size;
- (void)sizeToSession;
- (VTermModifier)takeModifiers;
@end

@implementation TermView

- (instancetype)initWithFrame:(CGRect)frame
{
	if ((self = [super initWithFrame:frame]) == nil) {
		return nil;
	}
	self.backgroundColor = UIColor.blackColor;
	self.opaque = YES;
	// (the picture pinned to the top left, never scaled: with "redraw" UIKit stretched the old one to the new frame
	// for as long as the keyboard's animation ran, and drew it anew only at its end -- 0.1, the owner)
	self.contentMode = UIViewContentModeTopLeft;
	self.layer.contentsGravity = kCAGravityTopLeft;
	CGFloat size = [NSUserDefaults.standardUserDefaults doubleForKey:kFontSizeKey];
	[self setFontSize:size >= FONT_MIN ? size : 13.0];
	return self;
}

- (void)setFontSize:(CGFloat)size
{
	size = MAX(FONT_MIN, MIN(FONT_MAX, size));
	_font = [UIFont monospacedSystemFontOfSize:size weight:UIFontWeightRegular];
	CTFontRef ct = (__bridge CTFontRef)_font;
	UniChar m = 'M';
	CGGlyph g;
	CGSize adv;

	CTFontGetGlyphsForCharacters(ct, &m, &g, 1);
	CTFontGetAdvancesForGlyphs(ct, kCTFontOrientationHorizontal, &g, &adv, 1);
	_cellWidth = ceil(adv.width * 2) / 2;
	_asciiAdvance = adv.width;
	_boldFont = [UIFont monospacedSystemFontOfSize:size weight:UIFontWeightBold];
	_ascent = ceil(CTFontGetAscent(ct));
	_cellHeight = ceil(CTFontGetAscent(ct) + CTFontGetDescent(ct) + CTFontGetLeading(ct)) + 1;
	[NSUserDefaults.standardUserDefaults setDouble:size forKey:kFontSizeKey];
	[self sizeToSession];
	[self setNeedsDisplay];
}

- (void)sizeToSession
{
	if (_session == nil || _cellWidth <= 0) {
		return;
	}
	CGFloat height = _visibleHeight > 0 ? MIN(_visibleHeight, self.bounds.size.height) : self.bounds.size.height;
	int cols = (int)floor(self.bounds.size.width / _cellWidth);
	int rows = (int)floor(height / _cellHeight);

	[_session resizeRows:rows cols:cols];
}

- (void)setVisibleHeight:(CGFloat)height
{
	if (height == _visibleHeight) {
		return;
	}
	_visibleHeight = height;
	[self sizeToSession];
	[self setNeedsDisplay];
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	[self sizeToSession];
}

- (void)setSession:(TermSession *)session
{
	_session = session;
	_scrollOffset = 0;
	[self sizeToSession];
	[self setNeedsDisplay];
}

// rows [a, b) of the live screen drawn again (all of it when scrolled back: the rows are not where they are)
- (void)invalidateRowsFrom:(int)a to:(int)b
{
	if (_scrollOffset != 0) {
		[self setNeedsDisplay];
		return;
	}
	[self setNeedsDisplayInRect:CGRectMake(0, a * _cellHeight, self.bounds.size.width, (b - a) * _cellHeight)];
}

// the cells of row Y of what is shown (the live screen, or a line scrolled back)
- (int)cellsOfRow:(int)y into:(VTermScreenCell *)out max:(int)max
{
	TermSession *s = _session;
	NSInteger sb = (NSInteger)s.scrollback.count;
	NSInteger line = (NSInteger)y - _scrollOffset;

	if (line < 0) {
		NSInteger idx = sb + line;

		if (idx < 0) {
			return 0;
		}
		TermLine *l = s.scrollback[(NSUInteger)idx];
		int n = MIN(l->cols, max);

		memcpy(out, l->cells, sizeof(VTermScreenCell) * (size_t)n);
		return n;
	}
	int n = MIN(s->cols, max);

	for (int x = 0; x < n; x++) {
		vterm_screen_get_cell(s->screen, (VTermPos){ .row = (int)line, .col = x }, &out[x]);
	}
	return n;
}

// (0.1: every cell made its own font, colour, attributes and line, the whole screen at each change -- with a lot of
// output the main thread fell behind and the app hung for a while, the owner. Now: only the rows that changed, and
// a row's cells in runs of the same look, ASCII in one line each; fonts, colours and attributes made once)
static uint32_t
rgb_of(VTermScreen *screen, VTermColor c)
{
	vterm_screen_convert_color_to_rgb(screen, &c);
	return (uint32_t)c.rgb.red << 16 | (uint32_t)c.rgb.green << 8 | c.rgb.blue;
}

- (UIColor *)colorRGB:(uint32_t)rgb
{
	static NSMutableDictionary<NSNumber *, UIColor *> *cache;
	NSNumber *key = @(rgb);
	UIColor *c;

	if (cache == nil) {
		cache = [NSMutableDictionary dictionary];
	}
	if ((c = cache[key]) == nil) {
		c = [UIColor colorWithRed:(rgb >> 16) / 255.0 green:((rgb >> 8) & 0xff) / 255.0 blue:(rgb & 0xff) / 255.0 alpha:1];
		cache[key] = c;
	}
	return c;
}

- (NSDictionary *)attrsFG:(uint32_t)rgb bold:(BOOL)bold underline:(BOOL)under strike:(BOOL)strike
{
	static NSMutableDictionary<NSNumber *, NSDictionary *> *cache;
	static CGFloat cachedSize;
	uint64_t k = (uint64_t)rgb << 3 | (uint64_t)bold << 2 | (uint64_t)under << 1 | (uint64_t)strike;
	NSDictionary *d;

	if (cache == nil || cachedSize != _font.pointSize) {
		cache = [NSMutableDictionary dictionary];
		cachedSize = _font.pointSize;
		_boldFont = [UIFont monospacedSystemFontOfSize:_font.pointSize weight:UIFontWeightBold];
	}
	if ((d = cache[@(k)]) == nil) {
		NSMutableDictionary *m = [@{
			NSFontAttributeName: bold ? _boldFont : _font,
			NSForegroundColorAttributeName: [self colorRGB:rgb],
			// (ASCII in one line: each character exactly a cell wide)
			NSKernAttributeName: @(_cellWidth - _asciiAdvance),
		} mutableCopy];

		if (under) {
			m[NSUnderlineStyleAttributeName] = @(NSUnderlineStyleSingle);
		}
		if (strike) {
			m[NSStrikethroughStyleAttributeName] = @(NSUnderlineStyleSingle);
		}
		d = m;
		cache[@(k)] = d;
	}
	return d;
}

- (void)drawText:(NSString *)text attrs:(NSDictionary *)attrs atX:(CGFloat)x top:(CGFloat)top context:(CGContextRef)ctx
{
	NSAttributedString *as = [[NSAttributedString alloc] initWithString:text attributes:attrs];
	CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);

	CGContextSetTextPosition(ctx, x, top + _ascent);
	CTLineDraw(line, ctx);
	CFRelease(line);
}

- (void)drawRect:(CGRect)dirty
{
	TermSession *s = _session;
	CGContextRef ctx = UIGraphicsGetCurrentContext();

	[UIColor.blackColor setFill];
	UIRectFill(dirty);
	if (s == nil) {
		return;
	}
	VTermScreenCell cells[512];
	int first = MAX(0, (int)floor(dirty.origin.y / _cellHeight));
	int last = MIN(s->rows - 1, (int)ceil(CGRectGetMaxY(dirty) / _cellHeight));

	CGContextSetTextMatrix(ctx, CGAffineTransformMakeScale(1, -1));
	for (int y = first; y <= last; y++) {
		int n = [self cellsOfRow:y into:cells max:512];
		CGFloat top = y * _cellHeight;

		for (int x = 0; x < n;) {
			VTermScreenCell *c = &cells[x];
			int w = c->width > 0 ? c->width : 1;
			BOOL reverse = c->attrs.reverse;
			VTermColor fgc = reverse ? c->bg : c->fg, bgc = reverse ? c->fg : c->bg;
			uint32_t fg = rgb_of(s->screen, fgc), bg = rgb_of(s->screen, bgc);
			BOOL paint_bg = !VTERM_COLOR_IS_DEFAULT_BG(&bgc) || reverse;
			BOOL ascii = w == 1 && c->chars[1] == 0 && c->chars[0] < 0x7f;
			int run = 1;

			// the cells after it that look the same (ASCII runs only: wide and combined ones are drawn alone)
			if (ascii) {
				while (x + run < n) {
					VTermScreenCell *d = &cells[x + run];
					BOOL drev = d->attrs.reverse;
					VTermColor dfg = drev ? d->bg : d->fg, dbg = drev ? d->fg : d->bg;

					if (d->width != 1 || d->chars[1] != 0 || d->chars[0] >= 0x7f || drev != reverse ||
					    d->attrs.bold != c->attrs.bold || d->attrs.underline != c->attrs.underline ||
					    d->attrs.strike != c->attrs.strike || rgb_of(s->screen, dfg) != fg ||
					    rgb_of(s->screen, dbg) != bg || (!VTERM_COLOR_IS_DEFAULT_BG(&dbg) || drev) != paint_bg) {
						break;
					}
					run++;
				}
			}
			if (paint_bg) {
				[[self colorRGB:bg] setFill];
				UIRectFill(CGRectMake(x * _cellWidth, top, _cellWidth * (ascii ? run : w), _cellHeight));
			}
			NSDictionary *attrs = [self attrsFG:fg bold:c->attrs.bold underline:c->attrs.underline != 0
			    strike:c->attrs.strike];

			if (ascii) {
				char buf[512];
				BOOL blank = YES;

				for (int k = 0; k < run; k++) {
					uint32_t ch = cells[x + k].chars[0];

					buf[k] = ch >= 0x20 ? (char)ch : ' ';
					blank = blank && buf[k] == ' ';
				}
				if (!blank || c->attrs.underline || c->attrs.strike) {
					NSString *str = [[NSString alloc] initWithBytes:buf length:(NSUInteger)run encoding:NSASCIIStringEncoding];

					[self drawText:str attrs:attrs atX:x * _cellWidth top:top context:ctx];
				}
				x += run;
				continue;
			}
			if (c->chars[0] != 0) {
				NSMutableString *str = [NSMutableString string];

				for (int k = 0; k < VTERM_MAX_CHARS_PER_CELL && c->chars[k] != 0; k++) {
					uint32_t cp = c->chars[k];

					[str appendString:[[NSString alloc] initWithBytes:&cp length:4 encoding:NSUTF32LittleEndianStringEncoding] ?: @"?"];
				}
				[self drawText:str attrs:attrs atX:x * _cellWidth top:top context:ctx];
			}
			x += w;
		}
	}
	// the cursor: a block, when it is on the live screen
	if (_scrollOffset == 0 && s->cursorVisible && !s->ended && s->cursor.row < s->rows && s->cursor.col < s->cols) {
		CGRect cr = CGRectMake(s->cursor.col * _cellWidth, s->cursor.row * _cellHeight, _cellWidth, _cellHeight);

		[[UIColor colorWithWhite:0.85 alpha:self.isFirstResponder ? 0.55 : 0.0] setFill];
		UIRectFillUsingBlendMode(cr, kCGBlendModeNormal);
		if (!self.isFirstResponder) {
			[[UIColor colorWithWhite:0.85 alpha:0.8] setStroke];
			UIRectFrame(cr);
		}
	}
}

// the visible text, for "Copy"
- (NSString *)visibleText
{
	NSMutableString *out = [NSMutableString string];
	VTermScreenCell cells[512];

	for (int y = 0; y < _session->rows; y++) {
		int n = [self cellsOfRow:y into:cells max:512];
		NSMutableString *line = [NSMutableString string];

		for (int x = 0; x < n; x += cells[x].width > 0 ? cells[x].width : 1) {
			uint32_t cp = cells[x].chars[0] ? cells[x].chars[0] : ' ';

			[line appendString:[[NSString alloc] initWithBytes:&cp length:4 encoding:NSUTF32LittleEndianStringEncoding] ?: @" "];
		}
		while ([line hasSuffix:@" "]) {
			[line deleteCharactersInRange:NSMakeRange(line.length - 1, 1)];
		}
		[out appendFormat:@"%@\n", line];
	}
	return [out stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet];
}

// ---- keyboard

- (BOOL)canBecomeFirstResponder
{
	return YES;
}

// (the cursor is a filled block with the keyboard, an outline without: its row drawn again)
- (BOOL)becomeFirstResponder
{
	BOOL r = [super becomeFirstResponder];

	[self setNeedsDisplay];
	return r;
}

- (BOOL)resignFirstResponder
{
	BOOL r = [super resignFirstResponder];

	[self setNeedsDisplay];
	return r;
}

- (BOOL)hasText
{
	return YES;
}

- (UIView *)inputAccessoryView
{
	return _accessory;
}

- (UITextAutocorrectionType)autocorrectionType
{
	return UITextAutocorrectionTypeNo;
}

- (UITextAutocapitalizationType)autocapitalizationType
{
	return UITextAutocapitalizationTypeNone;
}

- (UITextSpellCheckingType)spellCheckingType
{
	return UITextSpellCheckingTypeNo;
}

- (UITextSmartQuotesType)smartQuotesType
{
	return UITextSmartQuotesTypeNo;
}

- (UITextSmartDashesType)smartDashesType
{
	return UITextSmartDashesTypeNo;
}

- (UITextSmartInsertDeleteType)smartInsertDeleteType
{
	return UITextSmartInsertDeleteTypeNo;
}

- (UIKeyboardAppearance)keyboardAppearance
{
	return UIKeyboardAppearanceDark;
}

- (UIKeyboardType)keyboardType
{
	return UIKeyboardTypeASCIICapable;
}

- (VTermModifier)takeModifiers
{
	VTermModifier mod = VTERM_MOD_NONE;

	if (_ctrlSticky) {
		mod |= VTERM_MOD_CTRL;
	}
	if (_altSticky) {
		mod |= VTERM_MOD_ALT;
	}
	if (_ctrlSticky || _altSticky) {
		_ctrlSticky = _altSticky = NO;
		if (_onModifierChange) {
			_onModifierChange();
		}
	}
	return mod;
}

- (void)insertText:(NSString *)text
{
	_scrollOffset = 0;
	VTermModifier mod = [self takeModifiers];

	if (mod != VTERM_MOD_NONE && text.length == 1) {
		unichar c = [text characterAtIndex:0];

		// (libvterm makes Ctrl+letter the control character -- ^C, ^D -- for a..z only; an upper-case letter it
		// sends as "CSI 67;5u", which a shell does not read: 0.1, the owner)
		if ((mod & VTERM_MOD_CTRL) && c >= 'A' && c <= 'Z') {
			c = (unichar)(c + 32);
		}
		[_session sendChar:c mod:mod];
		return;
	}
	[_session sendText:text];
}

- (void)deleteBackward
{
	_scrollOffset = 0;
	[_session sendKey:VTERM_KEY_BACKSPACE mod:[self takeModifiers]];
}

// a hardware keyboard: arrows, escape, tab, the modifiers
- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event
{
	BOOL handled = NO;

	for (UIPress *press in presses) {
		UIKey *key = press.key;

		if (key == nil) {
			continue;
		}
		VTermModifier mod = VTERM_MOD_NONE;

		if (key.modifierFlags & UIKeyModifierControl) {
			mod |= VTERM_MOD_CTRL;
		}
		if (key.modifierFlags & UIKeyModifierAlternate) {
			mod |= VTERM_MOD_ALT;
		}
		if (key.modifierFlags & UIKeyModifierShift) {
			mod |= VTERM_MOD_SHIFT;
		}
		VTermKey vk = VTERM_KEY_NONE;

		switch (key.keyCode) {
		case UIKeyboardHIDUsageKeyboardUpArrow: vk = VTERM_KEY_UP; break;
		case UIKeyboardHIDUsageKeyboardDownArrow: vk = VTERM_KEY_DOWN; break;
		case UIKeyboardHIDUsageKeyboardLeftArrow: vk = VTERM_KEY_LEFT; break;
		case UIKeyboardHIDUsageKeyboardRightArrow: vk = VTERM_KEY_RIGHT; break;
		case UIKeyboardHIDUsageKeyboardEscape: vk = VTERM_KEY_ESCAPE; break;
		case UIKeyboardHIDUsageKeyboardTab: vk = VTERM_KEY_TAB; break;
		case UIKeyboardHIDUsageKeyboardHome: vk = VTERM_KEY_HOME; break;
		case UIKeyboardHIDUsageKeyboardEnd: vk = VTERM_KEY_END; break;
		case UIKeyboardHIDUsageKeyboardPageUp: vk = VTERM_KEY_PAGEUP; break;
		case UIKeyboardHIDUsageKeyboardPageDown: vk = VTERM_KEY_PAGEDOWN; break;
		case UIKeyboardHIDUsageKeyboardDeleteForward: vk = VTERM_KEY_DEL; break;
		default: break;
		}
		if (vk != VTERM_KEY_NONE) {
			[_session sendKey:vk mod:mod];
			handled = YES;
		} else if ((mod & (VTERM_MOD_CTRL | VTERM_MOD_ALT)) && key.charactersIgnoringModifiers.length == 1) {
			unichar c = [key.charactersIgnoringModifiers characterAtIndex:0];

			if ((mod & VTERM_MOD_CTRL) && c >= 'A' && c <= 'Z') {
				c = (unichar)(c + 32);                 /* (see insertText: lower case for ^C) */
			}
			[_session sendChar:c mod:mod & ~VTERM_MOD_SHIFT];
			handled = YES;
		}
	}
	if (handled) {
		_scrollOffset = 0;
	} else {
		[super pressesBegan:presses withEvent:event];
	}
}

// ---- the edit menu: paste, copy what is shown

- (BOOL)canPerformAction:(SEL)action withSender:(id)sender
{
	if (action == @selector(paste:)) {
		return UIPasteboard.generalPasteboard.hasStrings;
	}
	if (action == @selector(copy:)) {
		return YES;
	}
	return NO;
}

- (void)paste:(id)sender
{
	(void)sender;
	_scrollOffset = 0;
	[_session paste:UIPasteboard.generalPasteboard.string];
}

- (void)copy:(id)sender
{
	(void)sender;
	UIPasteboard.generalPasteboard.string = [self visibleText];
}

@end

// ------------------------------------------------------------------------------------------------ the controller

@interface TermController : UIViewController <TermSessionDelegate, UITableViewDataSource, UITableViewDelegate>
@property (strong) TermView *term;
@property (strong) NSMutableArray<TermSession *> *sessions;
@property (strong) UIView *drawer;
@property (strong) UITableView *drawerTable;
@property (strong) UIButton *ctrlButton, *altButton;
@property (assign) CGFloat keyboardHeight;
@property (assign) CGFloat pinchStart;
@property (assign) CGFloat panRemainder;
@end

@implementation TermController

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.view.backgroundColor = UIColor.blackColor;
	_sessions = [NSMutableArray array];
	_term = [[TermView alloc] initWithFrame:self.view.bounds];
	_term.accessory = [self makeExtraKeys];
	__weak TermController *weakSelf = self;
	_term.onModifierChange = ^{
		[weakSelf updateModifierButtons];
	};
	[self.view addSubview:_term];

	[_term addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapped:)]];
	[_term addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longPressed:)]];
	[_term addGestureRecognizer:[[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(pinched:)]];
	UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(panned:)];
	pan.maximumNumberOfTouches = 1;
	[_term addGestureRecognizer:pan];
	UIScreenEdgePanGestureRecognizer *edge = [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self
	    action:@selector(edgePanned:)];
	edge.edges = UIRectEdgeLeft;
	[self.view addGestureRecognizer:edge];
	[pan requireGestureRecognizerToFail:edge];

	[self makeDrawer];
	[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(keyboardChanged:)
	    name:UIKeyboardWillChangeFrameNotification object:nil];
	[self newSession];
}

- (void)viewDidAppear:(BOOL)animated
{
	[super viewDidAppear:animated];
	[_term becomeFirstResponder];
}

- (BOOL)prefersStatusBarHidden
{
	return NO;
}

- (UIStatusBarStyle)preferredStatusBarStyle
{
	return UIStatusBarStyleLightContent;
}

- (void)viewDidLayoutSubviews
{
	[super viewDidLayoutSubviews];
	[self layoutTerm];
}

- (void)layoutTerm
{
	UIEdgeInsets safe = self.view.safeAreaInsets;
	CGRect b = self.view.bounds;
	CGRect frame = CGRectMake(safe.left + 2, safe.top, b.size.width - safe.left - safe.right - 4,
	    b.size.height - safe.top - safe.bottom);

	// (the view the whole safe area, changed only by a rotation; the keyboard changes the rows it draws)
	if (!CGRectEqualToRect(_term.frame, frame)) {
		[UIView performWithoutAnimation:^{
			self.term.frame = frame;
		}];
	}
	_term.visibleHeight = b.size.height - safe.top - MAX(_keyboardHeight, safe.bottom);
	_drawer.frame = CGRectMake(_drawer.frame.origin.x, 0, MIN(300, b.size.width * 0.8), b.size.height);
}

- (void)keyboardChanged:(NSNotification *)note
{
	CGRect end = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
	CGRect inView = [self.view convertRect:end fromView:nil];

	_keyboardHeight = MAX(0, CGRectGetMaxY(self.view.bounds) - inView.origin.y);
	[self layoutTerm];
}

// ---- sessions

- (void)newSession
{
	static NSInteger counter;
	int cols = MAX(20, (int)(_term.bounds.size.width / MAX(_term.cellWidth, 1)));
	int rows = MAX(5, (int)(_term.bounds.size.height / MAX(_term.cellHeight, 1)));
	TermSession *s = [[TermSession alloc] initWithRows:rows cols:cols number:++counter];

	s.delegate = self;
	[_sessions addObject:s];
	_term.session = s;
	[_drawerTable reloadData];
}

- (void)sessionChanged:(TermSession *)session
{
	if (session == _term.session) {
		[_term setNeedsDisplay];
	}
	if (_drawer.frame.origin.x >= 0) {
		[_drawerTable reloadData];
	}
}

- (void)session:(TermSession *)session damagedRowsFrom:(int)a to:(int)b
{
	if (session == _term.session) {
		[_term invalidateRowsFrom:a to:b];
	}
}

- (void)sessionEnded:(TermSession *)session
{
	[self sessionChanged:session];
}

// ---- the drawer (Termux's: the sessions, and a new one)

- (void)makeDrawer
{
	_drawer = [[UIView alloc] initWithFrame:CGRectMake(-300, 0, 300, self.view.bounds.size.height)];
	_drawer.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.98];
	_drawer.layer.shadowOpacity = 0.6;
	_drawer.layer.shadowRadius = 12;
	_drawerTable = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
	_drawerTable.backgroundColor = UIColor.clearColor;
	_drawerTable.dataSource = self;
	_drawerTable.delegate = self;
	_drawerTable.translatesAutoresizingMaskIntoConstraints = NO;
	UIButton *add = [UIButton buttonWithType:UIButtonTypeSystem];
	[add setTitle:NSLocalizedString(@"New session", nil) forState:UIControlStateNormal];
	add.titleLabel.font = [UIFont boldSystemFontOfSize:17];
	[add addTarget:self action:@selector(addTapped) forControlEvents:UIControlEventTouchUpInside];
	add.translatesAutoresizingMaskIntoConstraints = NO;
	[_drawer addSubview:_drawerTable];
	[_drawer addSubview:add];
	[NSLayoutConstraint activateConstraints:@[
		[_drawerTable.topAnchor constraintEqualToAnchor:_drawer.safeAreaLayoutGuide.topAnchor],
		[_drawerTable.leadingAnchor constraintEqualToAnchor:_drawer.leadingAnchor],
		[_drawerTable.trailingAnchor constraintEqualToAnchor:_drawer.trailingAnchor],
		[_drawerTable.bottomAnchor constraintEqualToAnchor:add.topAnchor],
		[add.leadingAnchor constraintEqualToAnchor:_drawer.leadingAnchor],
		[add.trailingAnchor constraintEqualToAnchor:_drawer.trailingAnchor],
		[add.heightAnchor constraintEqualToConstant:56],
		[add.bottomAnchor constraintEqualToAnchor:_drawer.safeAreaLayoutGuide.bottomAnchor],
	]];
	[self.view addSubview:_drawer];
}

- (void)showDrawer:(BOOL)show
{
	[_drawerTable reloadData];
	[UIView animateWithDuration:0.22 animations:^{
		CGRect f = self.drawer.frame;

		f.origin.x = show ? 0 : -f.size.width - 20;
		self.drawer.frame = f;
	}];
	if (show) {
		[_term resignFirstResponder];
	} else {
		[_term becomeFirstResponder];
	}
}

- (void)edgePanned:(UIScreenEdgePanGestureRecognizer *)g
{
	if (g.state == UIGestureRecognizerStateEnded) {
		[self showDrawer:YES];
	}
}

- (void)addTapped
{
	[self showDrawer:NO];
	[self newSession];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	(void)tableView, (void)section;
	return (NSInteger)_sessions.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"s"] ?:
	    [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"s"];
	TermSession *s = _sessions[(NSUInteger)indexPath.row];

	cell.backgroundColor = s == _term.session ? [UIColor colorWithWhite:0.25 alpha:1] : UIColor.clearColor;
	cell.textLabel.textColor = UIColor.whiteColor;
	cell.detailTextLabel.textColor = UIColor.lightGrayColor;
	cell.textLabel.text = [NSString stringWithFormat:@"[%ld] %@", (long)s.number, s.title];
	cell.detailTextLabel.text = s->ended ? NSLocalizedString(@"ended", nil) :
	    [NSString stringWithFormat:@"pid %d, %d x %d", s->pid, s->cols, s->rows];
	return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	_term.session = _sessions[(NSUInteger)indexPath.row];
	[self showDrawer:NO];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	TermSession *s = _sessions[(NSUInteger)indexPath.row];
	UIContextualAction *kill = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
	    title:NSLocalizedString(@"Close", nil) handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
		(void)a, (void)v;
		[s close];
		[self.sessions removeObject:s];
		if (self.sessions.count == 0) {
			[self newSession];
		} else if (self.term.session == s) {
			self.term.session = self.sessions.lastObject;
		}
		[self.drawerTable reloadData];
		done(YES);
	}];

	return [UISwipeActionsConfiguration configurationWithActions:@[ kill ]];
}

// ---- touches

- (void)tapped:(UITapGestureRecognizer *)g
{
	(void)g;
	if (_drawer.frame.origin.x >= 0) {
		[self showDrawer:NO];
		return;
	}
	if (_term.isFirstResponder) {
		[_term resignFirstResponder];
	} else {
		[_term becomeFirstResponder];
	}
}

- (void)longPressed:(UILongPressGestureRecognizer *)g
{
	if (g.state != UIGestureRecognizerStateBegan) {
		return;
	}
	CGPoint p = [g locationInView:_term];
	UIMenuController *menu = UIMenuController.sharedMenuController;

	[_term becomeFirstResponder];
	[menu showMenuFromView:_term rect:CGRectMake(p.x, p.y, 1, 1)];
}

- (void)pinched:(UIPinchGestureRecognizer *)g
{
	if (g.state == UIGestureRecognizerStateBegan) {
		_pinchStart = _term.font.pointSize;
	} else if (g.state == UIGestureRecognizerStateChanged) {
		CGFloat size = round(_pinchStart * g.scale);

		if (size != _term.font.pointSize) {
			[_term setFontSize:size];
		}
	}
}

// a drag up and down scrolls back through what went off the top
- (void)panned:(UIPanGestureRecognizer *)g
{
	TermSession *s = _term.session;

	if (s == nil || s->altScreen) {
		return;
	}
	if (g.state == UIGestureRecognizerStateBegan) {
		_panRemainder = 0;
	}
	CGFloat dy = [g translationInView:_term].y + _panRemainder;
	NSInteger lines = (NSInteger)(dy / _term.cellHeight);

	_panRemainder = dy - lines * _term.cellHeight;
	[g setTranslation:CGPointZero inView:_term];
	if (lines != 0) {
		_term.scrollOffset = MAX(0, MIN((NSInteger)s.scrollback.count, _term.scrollOffset + lines));
		[_term setNeedsDisplay];
	}
}

// ---- the extra keys (Termux's two rows)

- (UIButton *)keyButton:(NSString *)title tag:(NSInteger)tag
{
	UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];

	[b setTitle:title forState:UIControlStateNormal];
	[b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
	[b setTitleColor:UIColor.lightGrayColor forState:UIControlStateHighlighted];
	b.titleLabel.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightMedium];
	b.tag = tag;
	[b addTarget:self action:@selector(extraKey:) forControlEvents:UIControlEventTouchUpInside];
	return b;
}

enum { K_ESC = 1, K_SLASH, K_DASH, K_HOME, K_UP, K_END, K_PGUP, K_TAB, K_CTRL, K_ALT, K_LEFT, K_DOWN, K_RIGHT, K_PGDN };

- (UIView *)makeExtraKeys
{
	UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 84)];
	NSArray *rows = @[
		@[ @[ @"ESC", @(K_ESC) ], @[ @"/", @(K_SLASH) ], @[ @"-", @(K_DASH) ], @[ @"HOME", @(K_HOME) ],
		   @[ @"↑", @(K_UP) ], @[ @"END", @(K_END) ], @[ @"PGUP", @(K_PGUP) ] ],
		@[ @[ @"TAB", @(K_TAB) ], @[ @"CTRL", @(K_CTRL) ], @[ @"ALT", @(K_ALT) ], @[ @"←", @(K_LEFT) ],
		   @[ @"↓", @(K_DOWN) ], @[ @"→", @(K_RIGHT) ], @[ @"PGDN", @(K_PGDN) ] ],
	];
	UIStackView *column = [[UIStackView alloc] init];

	bar.backgroundColor = UIColor.blackColor;
	bar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
	column.axis = UILayoutConstraintAxisVertical;
	column.distribution = UIStackViewDistributionFillEqually;
	column.translatesAutoresizingMaskIntoConstraints = NO;
	for (NSArray *row in rows) {
		UIStackView *line = [[UIStackView alloc] init];

		line.axis = UILayoutConstraintAxisHorizontal;
		line.distribution = UIStackViewDistributionFillEqually;
		for (NSArray *k in row) {
			UIButton *b = [self keyButton:k[0] tag:[k[1] integerValue]];

			if ([k[1] integerValue] == K_CTRL) {
				_ctrlButton = b;
			} else if ([k[1] integerValue] == K_ALT) {
				_altButton = b;
			}
			[line addArrangedSubview:b];
		}
		[column addArrangedSubview:line];
	}
	[bar addSubview:column];
	[NSLayoutConstraint activateConstraints:@[
		[column.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor],
		[column.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor],
		[column.topAnchor constraintEqualToAnchor:bar.topAnchor],
		[column.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor],
	]];
	return bar;
}

- (void)updateModifierButtons
{
	[_ctrlButton setTitleColor:_term.ctrlSticky ? UIColor.systemTealColor : UIColor.whiteColor forState:UIControlStateNormal];
	[_altButton setTitleColor:_term.altSticky ? UIColor.systemTealColor : UIColor.whiteColor forState:UIControlStateNormal];
}

- (void)extraKey:(UIButton *)b
{
	TermSession *s = _term.session;
	VTermModifier mod;

	_term.scrollOffset = 0;
	switch (b.tag) {
	case K_CTRL:
		_term.ctrlSticky = !_term.ctrlSticky;
		[self updateModifierButtons];
		return;
	case K_ALT:
		_term.altSticky = !_term.altSticky;
		[self updateModifierButtons];
		return;
	default:
		break;
	}
	mod = [_term takeModifiers];
	switch (b.tag) {
	case K_ESC: [s sendKey:VTERM_KEY_ESCAPE mod:mod]; break;
	case K_SLASH: [s sendChar:'/' mod:mod]; break;
	case K_DASH: [s sendChar:'-' mod:mod]; break;
	case K_HOME: [s sendKey:VTERM_KEY_HOME mod:mod]; break;
	case K_UP: [s sendKey:VTERM_KEY_UP mod:mod]; break;
	case K_END: [s sendKey:VTERM_KEY_END mod:mod]; break;
	case K_PGUP: [s sendKey:VTERM_KEY_PAGEUP mod:mod]; break;
	case K_TAB: [s sendKey:VTERM_KEY_TAB mod:mod]; break;
	case K_LEFT: [s sendKey:VTERM_KEY_LEFT mod:mod]; break;
	case K_DOWN: [s sendKey:VTERM_KEY_DOWN mod:mod]; break;
	case K_RIGHT: [s sendKey:VTERM_KEY_RIGHT mod:mod]; break;
	case K_PGDN: [s sendKey:VTERM_KEY_PAGEDOWN mod:mod]; break;
	default: break;
	}
	[_term setNeedsDisplay];
}

@end

// ------------------------------------------------------------------------------------------------ the application

@interface TermApp : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation TermApp

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options
{
	(void)application, (void)options;
	signal(SIGPIPE, SIG_IGN);
	self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
	self.window.rootViewController = [TermController new];
	self.window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
	[self.window makeKeyAndVisible];
	return YES;
}

@end

int
main(int argc, char *argv[])
{
	@autoreleasepool {
		return UIApplicationMain(argc, argv, nil, NSStringFromClass(TermApp.class));
	}
}
