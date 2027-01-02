#import <stdatomic.h>
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <UserNotifications/UserNotifications.h>
#include <libproc.h>
#include <signal.h>
#include <stdio.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#include <unistd.h>
#include "ghostty.h"
#include "bridge.h"
#include "files.h"

// The Ghostty ABI, its AppKit views, and all callbacks are owned by the main thread.
@class HGSurface;
static ghostty_app_t engine;
static ghostty_config_t config;
static NSMutableDictionary<NSString *, HGSurface *> *surfaces;
static NSMutableDictionary<NSString *, NSWindow *> *windows;
static hg_event_cb eventCallback;
static NSString *lastWindow;
static NSString *resourcePath;
static CFMachPortRef globalTap;
static CFRunLoopSourceRef globalSource;
static id localMonitor;
static id themeObserver;
static BOOL shuttingDown;
static BOOL transparencyEnabled = YES;
static NSMutableArray<NSString *> *activeKeyTexts;
// 點擊或打字取消選取時可以複製的終端機。換到另一個終端機且它留有舊選取時清成 nil，舊選取取消後才恢復，
// 否則舊選取會蓋掉剛在別處複製的內容。
static __weak HGSurface *copyOnClear;

static NSMutableArray<id> *observers;
static void flushLatest(NSString *identifier);
static void emit(NSString *window, NSDictionary *event) {
    if (!eventCallback || shuttingDown || !window) return;
    // 其他事件不可搶在暫存的事件之前（見 emitLatest）。
    if (![@[@"title",@"cwd",@"program-status"] containsObject:event[@"type"]]) flushLatest(event[@"id"]);
    NSData *json = [NSJSONSerialization dataWithJSONObject:event options:0 error:nil];
    NSString *text = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    eventCallback(window.UTF8String, text.UTF8String);
}
static NSString *str(const char *s) { return s ? [NSString stringWithUTF8String:s] ?: @"" : @""; }
static ghostty_input_mods_e mods(NSEventModifierFlags flags) {
    int m = 0;
    if (flags & NSEventModifierFlagShift) m |= GHOSTTY_MODS_SHIFT;
    if (flags & NSEventModifierFlagControl) m |= GHOSTTY_MODS_CTRL;
    if (flags & NSEventModifierFlagOption) m |= GHOSTTY_MODS_ALT;
    if (flags & NSEventModifierFlagCommand) m |= GHOSTTY_MODS_SUPER;
    if (flags & NSEventModifierFlagCapsLock) m |= GHOSTTY_MODS_CAPS;
    return m;
}
static ghostty_input_key_s keyEvent(NSEvent *event, ghostty_input_action_e action) {
    NSString *base = (event.type==NSEventTypeKeyDown||event.type==NSEventTypeKeyUp)?([event charactersByApplyingModifiers:0] ?: @""):@"";
    uint32_t cp = base.length ? [base characterAtIndex:0] : 0;
    if (base.length > 1 && CFStringIsSurrogateHighCharacter(cp)) cp = CFStringGetLongCharacterForSurrogatePair(cp,[base characterAtIndex:1]);
    ghostty_input_mods_e eventMods=mods(event.modifierFlags);
    return (ghostty_input_key_s){.action=action,.mods=eventMods,.consumed_mods=eventMods & ~(GHOSTTY_MODS_CTRL|GHOSTTY_MODS_SUPER),.keycode=event.keyCode,.unshifted_codepoint=cp};
}
static NSString *keyboardLayoutID(void) {
    TISInputSourceRef source=TISCopyCurrentKeyboardInputSource();
    if(!source)return nil;
    CFStringRef sourceID=TISGetInputSourceProperty(source,kTISPropertyInputSourceID);
    NSString *result=sourceID?[(__bridge NSString *)sourceID copy]:nil;
    CFRelease(source);
    return result;
}
// 目前的輸入來源是輸入法（注音、HiIme 等），不是單純的鍵盤配置（ABC 等）。
static BOOL inputSourceIsInputMethod(void) {
    TISInputSourceRef source=TISCopyCurrentKeyboardInputSource();
    if(!source)return NO;
    CFStringRef type=TISGetInputSourceProperty(source,kTISPropertyInputSourceType);
    BOOL result=type&&!CFEqual(type,kTISTypeKeyboardLayout);
    CFRelease(source);
    return result;
}
#ifdef HG_DEBUG_INPUT
static void inputTrace(NSString *stage,NSEvent *event,NSString *text,BOOL result) {
    // -characters throws for flagsChanged events.
    NSString *chars=(event.type==NSEventTypeKeyDown||event.type==NSEventTypeKeyUp)?event.characters:nil;
    unichar eventFirst=chars.length?[chars characterAtIndex:0]:0;
    unichar sentFirst=text.length?[text characterAtIndex:0]:0;
    NSLog(@"[HiGhostty keyboard] stage=%@ keyCode=%hu flags=%llu eventChars=%lu eventFirst=%04x sentChars=%lu sentFirst=%04x windowKey=%d result=%d",
          stage,event.keyCode,(unsigned long long)event.modifierFlags,(unsigned long)chars.length,
          eventFirst,(unsigned long)text.length,sentFirst,event.window.isKeyWindow,result);
    FILE *file=fopen("/private/tmp/highostty-keyboard.log","a");
    if(file){fprintf(file,"stage=%s keyCode=%hu flags=%llu eventChars=%lu eventFirst=%04x sentChars=%lu sentFirst=%04x windowKey=%d result=%d\n",
                     stage.UTF8String,event.keyCode,(unsigned long long)event.modifierFlags,(unsigned long)chars.length,
                     eventFirst,(unsigned long)text.length,sentFirst,event.window.isKeyWindow,result);fclose(file);}
}
#define HG_INPUT_TRACE(stage,event,text,result) inputTrace((stage),(event),(text),(result))
#else
#define HG_INPUT_TRACE(stage,event,text,result) ((void)(result))
#endif
static NSString *ghosttyCharacters(NSEvent *event) {
    NSString *text=event.characters;
    if(!text.length)return nil;
    if(text.length==1) {
        unichar c=[text characterAtIndex:0];
        if(c==0x7f)return nil;
        if(c<0x20)return [event charactersByApplyingModifiers:event.modifierFlags & ~NSEventModifierFlagControl];
        if(c>=0xF700 && c<=0xF8FF)return nil;
    }
    return text;
}
static BOOL getConfig(const char *key, void *out) { return config && ghostty_config_get(config,out,key,strlen(key)); }
static double numberConfig(const char *key, double fallback) { double value=fallback; getConfig(key,&value); return value; }
static NSString *stringConfig(const char *key) { const char *value=NULL; getConfig(key,&value); return str(value); }
static BOOL boolConfig(const char *key, BOOL fallback) { bool value=fallback; getConfig(key,&value); return value; }
static NSColor *backgroundColor(void) {
    ghostty_config_color_s color={21,25,31}; getConfig("background",&color);
    return [NSColor colorWithSRGBRed:color.r/255.0 green:color.g/255.0 blue:color.b/255.0 alpha:1];
}
static NSString *hexColor(NSColor *color) { return [NSString stringWithFormat:@"#%02x%02x%02x",(int)lround(color.redComponent*255),(int)lround(color.greenComponent*255),(int)lround(color.blueComponent*255)]; }
static void applyWindow(NSWindow *window);
static void configureGlobalKeys(void);
static bool nativeAction(ghostty_app_t app, ghostty_target_s target, ghostty_action_s action);

// UI 字串由前端 (i18n) 透過 set-strings 推入；沒有就用英文 fallback。
static NSDictionary<NSString *,NSString *> *uiStrings;
static NSString *L(NSString *key,NSString *fallback){NSString *v=uiStrings[key];return v.length?v:fallback;}
// 相對路徑先從 cwd 找，找不到再逐層往上到 git repo 根目錄（agent 常寫從根目錄算起的路徑）；不在 repo 裡就只看 cwd。
static NSArray<NSString *> *HGPathBases(NSString *cwd) {
    if(!cwd.length)return @[];
    NSMutableArray<NSString *> *bases=[NSMutableArray array];
    for(NSString *dir=cwd.stringByStandardizingPath;dir.isAbsolutePath;dir=dir.stringByDeletingLastPathComponent){
        [bases addObject:dir];
        // worktree 與 submodule 的 .git 是檔案，所以只看存在與否。
        if([NSFileManager.defaultManager fileExistsAtPath:[dir stringByAppendingPathComponent:@".git"]])return bases;
        if([dir isEqualToString:@"/"])break;
    }
    return @[cwd];
}
// 終端機文字裡的檔案路徑（右鍵選單、⌘點擊）：存在才回傳絕對路徑；網址等其他 scheme 回 nil。
// 依序試原字串、去掉結尾標點、再去掉結尾的 :行(:欄)，最後才去 #錨點與解百分比編碼；先存在的勝出，避免誤砍真實檔名。
static NSString *HGResolveTerminalPath(NSString *text,NSString *cwd,BOOL *isDir) {
    @try {
        NSString *(^unquote)(NSString *)=^NSString *(NSString *s){
            while(s.length>=2){unichar a=[s characterAtIndex:0];if(a==[s characterAtIndex:s.length-1]&&(a=='"'||a=='\''||a=='`'))s=[s substringWithRange:NSMakeRange(1,s.length-2)];else break;}
            return s;
        };
        NSString *p=unquote([text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]);
        if([p hasPrefix:@"file://"])p=[NSURL URLWithString:p].path;
        else if([p containsString:@"://"])return nil;
        if(!p.length)return nil;
        NSString *bare=p;while(bare.length&&[@".,;:)]" containsString:[bare substringFromIndex:bare.length-1]])bare=[bare substringToIndex:bare.length-1];
        bare=unquote(bare); // "src/a.ts", 這種引號後面接標點的
        NSMutableArray<NSString *> *candidates=[NSMutableArray arrayWithObjects:p,bare,nil];
        NSRange line=[bare rangeOfString:@"(:[0-9]+){1,2}$" options:NSRegularExpressionSearch];
        if(line.location!=NSNotFound)[candidates addObject:[bare substringToIndex:line.location]];
        // 連結目標（OSC 8）才常見的寫法：結尾 #錨點（a.ts#L12）、百分比編碼（my%20file.md）。
        for(NSString *candidate in candidates.copy){
            NSRange hash=[candidate rangeOfString:@"#"];
            NSString *plain=hash.location==NSNotFound?candidate:[candidate substringToIndex:hash.location];
            [candidates addObject:plain];
            NSString *decoded=plain.stringByRemovingPercentEncoding;if(decoded)[candidates addObject:decoded];
        }
        NSString *(^existing)(NSString *)=^NSString *(NSString *path){
            path=path.stringByStandardizingPath;
            return [NSFileManager.defaultManager fileExistsAtPath:path isDirectory:isDir]?path:nil;
        };
        NSMutableArray<NSString *> *relative=[NSMutableArray array];
        for(NSString *candidate in candidates){
            if(!candidate.length)continue;
            NSString *path=candidate.stringByExpandingTildeInPath;
            if(!path.isAbsolutePath){[relative addObject:path];continue;}
            NSString *found=existing(path);if(found)return found;
        }
        if(!relative.count)return nil;
        NSArray<NSString *> *bases=HGPathBases(cwd);
        for(NSString *base in bases)for(NSString *path in relative){
            // ../ 開頭明確是從 cwd 算起，往上層套用會跑出 repo。
            if(base!=bases.firstObject&&[path hasPrefix:@".."])continue;
            NSString *found=existing([base stringByAppendingPathComponent:path]);if(found)return found;
        }
    } @catch(NSException *exception) {}
    return nil;
}
@interface HGSurface : NSView <NSTextInputClient>
@property ghostty_surface_t surface;

@property NSString *owner;
@property BOOL tmux;
@property NSString *cwd;
@property NSString *title;
@property NSMutableAttributedString *marked;
@property BOOL closing;
@property NSDictionary *pendingTitle; // 尚未送給前端的最新標題／目錄事件（emitLatest）
@property NSDictionary *pendingCwd;
@property NSMutableDictionary<NSString *,NSString *> *pendingStatus; // 尚未送給前端的 OSC 7501 body（queueStatus）
@property NSMutableOrderedSet<NSString *> *pendingStatusOrder; // pendingStatus 的 key，由舊到新
@property NSTimeInterval lastLatest;
@property BOOL latestScheduled;
@property NSTimeInterval lastBell;
@property BOOL suspended;
@property BOOL occluded; // 上次告訴引擎的狀態；layout 會暫時全部設成 hidden，不能用 hidden 判斷
// 最近一次 layout 的位置（網頁座標、左上為原點）與當時網頁大小；視窗縮放途中據此按比例先行跟隨。
@property NSRect layoutRect;
@property NSRect layoutArea; // 同一視窗主區終端機的聯集（不含浮動頁籤）
@property NSSize layoutWebSize;
@property BOOL floating; // 屬於浮動頁籤：不受 `float` 洞影響，視窗縮放途中不跟著縮
@property BOOL pointerInside; // 滑鼠在此終端機上，且不在洞內
@property NSTrackingArea *tracking;
@property uint64_t rootStart;
@property int32_t rootPid;
@property int32_t primaryPid;
@property uint64_t primaryStart;
@property NSTimeInterval lastPerformKeyEvent;
@property BOOL hasLastPerformKeyEvent;
@property BOOL sawCommand; // 這次按鍵期間收到 doCommandBySelector:（輸入法沒吃、交回給 App 的鍵）
// Area (in this view's coordinates) hidden so the web overlay beneath shows through.
@property (weak) NSView *dragTarget; // WebView or floating terminal currently receiving a forwarded drag
@property (copy) NSArray<NSValue *> *cutouts; // overlay holes (disjoint), view coordinates
@property (copy) NSString *hoverLink; // 游標下的連結（MOUSE_OVER_LINK），右鍵選單判斷路徑用

@end
@implementation HGSurface
- (NSView *)hitTest:(NSPoint)point {
    if([self inCutout:[self convertPoint:point fromView:self.superview]])return nil;
    return [super hitTest:point];
}
- (BOOL)inCutout:(NSPoint)local {
    for(NSValue *hole in self.cutouts)if(NSPointInRect(local,hole.rectValue))return YES;
    return NO;
}
// Drags over an overlay hole belong to the floating terminal there, or else to the WebView (files panel etc.).
// 不靠 z-order：AppKit 可能把拖曳交給 a，也可能直接交給 b。
static NSView *findWebView(NSView *view); // defined below
- (NSView *)targetForDrag:(id<NSDraggingInfo>)sender {
    NSPoint point=sender.draggingLocation;
    if(![self inCutout:[self convertPoint:point fromView:nil]])return nil;
    for(HGSurface *s in surfaces.allValues){
        if(s==self||!s.floating||s.hidden||s.window!=self.window)continue;
        NSPoint local=[s convertPoint:point fromView:nil];
        if(NSPointInRect(local,s.bounds)&&![s inCutout:local])return s;
    }
    return findWebView(self.window.contentView);
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    _dragTarget=nil; // 上次放下被拒絕時不會有 conclude，殘留的目標會收不到這次的 entered
    return [self draggingUpdated:sender];
}
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    @try {
        NSView *target=[self targetForDrag:sender];
        BOOL entered=target!=_dragTarget;
        if(entered){
            if(_dragTarget)[(id<NSDraggingDestination>)_dragTarget draggingExited:sender];
            _dragTarget=target;
        }
        if(target){
            id<NSDraggingDestination> destination=(id<NSDraggingDestination>)target;
            NSDragOperation operation=entered?[destination draggingEntered:sender]:[destination draggingUpdated:sender];
            return [target isKindOfClass:HGSurface.class]?operation:HGFilesDropOperation(sender);
        }
        return [sender.draggingPasteboard.types containsObject:NSPasteboardTypeFileURL] ? NSDragOperationCopy : NSDragOperationNone;
    } @catch(NSException *exception) { [self reportInputException:exception]; return NSDragOperationNone; }
}
- (void)draggingExited:(id<NSDraggingInfo>)sender {
    @try { if(_dragTarget)[(id<NSDraggingDestination>)_dragTarget draggingExited:sender]; } @catch(NSException *exception) { [self reportInputException:exception]; }
    _dragTarget=nil;
}
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender {
    @try {
        if(_dragTarget)return [(id<NSDraggingDestination>)_dragTarget prepareForDragOperation:sender];
        return [sender.draggingPasteboard.types containsObject:NSPasteboardTypeFileURL];
    } @catch(NSException *exception) { [self reportInputException:exception]; return NO; }
}
- (void)concludeDragOperation:(id<NSDraggingInfo>)sender {
    NSView *target=_dragTarget;_dragTarget=nil;
    @try { if(target)[(id<NSDraggingDestination>)target concludeDragOperation:sender]; } @catch(NSException *exception) { [self reportInputException:exception]; }
}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    @try {
        if(_dragTarget)return [(id<NSDraggingDestination>)_dragTarget performDragOperation:sender];
        NSArray<NSURL *> *urls=[sender.draggingPasteboard readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey:@YES}];
        if(!urls.count||!_surface)return NO;
        NSMutableArray<NSString *> *quoted=[NSMutableArray array];
        for(NSURL *url in urls){NSString *path=url.path;if(!path.length)continue;[quoted addObject:HGEscapePath(path)];}
        if(!quoted.count)return NO;
        NSString *text=[quoted componentsJoinedByString:@" "];
        ghostty_surface_text(_surface,text.UTF8String,[text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
        return YES;
    } @catch(NSException *exception) { [self reportInputException:exception]; return NO; }
}
- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)isAccessibilityElement { return !self.hidden; }
- (NSString *)accessibilityRole { return NSAccessibilityTextAreaRole; }
- (NSString *)accessibilityLabel { return L(@"native.terminalLabel",@"Ghostty terminal"); }
- (NSString *)accessibilityHelp { return self.cwd ?: L(@"native.terminalHelp",@"Native terminal content"); }
- (BOOL)isAccessibilityFocused { return self.window.firstResponder==self; }
- (void)setAccessibilityFocused:(BOOL)focused { if(focused)[self.window makeFirstResponder:self]; }
- (id)accessibilityValue {
    if(!_surface)return @"";
    ghostty_selection_s selection={.top_left={.tag=GHOSTTY_POINT_SCREEN,.coord=GHOSTTY_POINT_COORD_TOP_LEFT},.bottom_right={.tag=GHOSTTY_POINT_SCREEN,.coord=GHOSTTY_POINT_COORD_BOTTOM_RIGHT}};
    ghostty_text_s text={0};if(!ghostty_surface_read_text(_surface,selection,&text))return @"";
    NSString *value=[[NSString alloc] initWithBytes:text.text length:text.text_len encoding:NSUTF8StringEncoding] ?: @"";
    ghostty_surface_free_text(_surface,&text);return value;
}
- (NSString *)exportText {
    if(!_surface)return nil;
    // SCREEN coordinates address Ghostty's retained screen, including scrollback.
    ghostty_selection_s selection={.top_left={.tag=GHOSTTY_POINT_SCREEN,.coord=GHOSTTY_POINT_COORD_TOP_LEFT},.bottom_right={.tag=GHOSTTY_POINT_SCREEN,.coord=GHOSTTY_POINT_COORD_BOTTOM_RIGHT}};
    ghostty_text_s text={0};if(!ghostty_surface_read_text(_surface,selection,&text))return nil;
    NSString *value=[[NSString alloc] initWithBytes:text.text length:text.text_len encoding:NSUTF8StringEncoding] ?: @"";
    ghostty_surface_free_text(_surface,&text);return value;
}
- (NSString *)exportBaseName {
    NSString *base=self.title.length?self.title:self.cwd.lastPathComponent;
    if(!base.length)base=@"terminal";
    NSCharacterSet *invalid=[NSCharacterSet characterSetWithCharactersInString:@"/:\\0"];
    base=[[base componentsSeparatedByCharactersInSet:invalid] componentsJoinedByString:@"-"];
    return base.length?base:@"terminal";
}
- (void)exportAsMarkdown:(id)sender {
    NSString *text=[self exportText];if(!text)return;
    NSUInteger longest=0,current=0;
    for(NSUInteger i=0;i<text.length;i++){if([text characterAtIndex:i]=='`'){current++;longest=MAX(longest,current);}else current=0;}
    NSString *fence=[@"" stringByPaddingToLength:MAX((NSUInteger)3,longest+1) withString:@"`" startingAtIndex:0];
    NSString *markdown=[NSString stringWithFormat:@"%@\n\n%@\n%@\n",fence,text,fence];
    NSSavePanel *panel=[NSSavePanel savePanel];UTType *markdownType=[UTType typeWithFilenameExtension:@"md"] ?: UTTypePlainText;panel.allowedContentTypes=@[markdownType];panel.nameFieldStringValue=[[self exportBaseName] stringByAppendingPathExtension:@"md"];
    if([panel runModal]!=NSModalResponseOK||!panel.URL)return;
    NSError *error=nil;if(![markdown writeToURL:panel.URL atomically:YES encoding:NSUTF8StringEncoding error:&error]){NSAlert *alert=[NSAlert new];alert.messageText=L(@"native.exportMarkdownFailed",@"Could not export Markdown");alert.informativeText=error.localizedDescription ?: L(@"native.writeFailed",@"Failed to write file");[alert runModal];}
}
- (void)exportAsPDF:(id)sender {
    NSString *text=[self exportText];if(!text)return;
    NSSavePanel *panel=[NSSavePanel savePanel];panel.allowedContentTypes=@[UTTypePDF];panel.nameFieldStringValue=[[self exportBaseName] stringByAppendingPathExtension:@"pdf"];
    if([panel runModal]!=NSModalResponseOK||!panel.URL)return;
    NSPrintInfo *info=[NSPrintInfo.sharedPrintInfo copy];info.paperSize=NSMakeSize(595.28,841.89);info.topMargin=36;info.bottomMargin=36;info.leftMargin=36;info.rightMargin=36;info.horizontalPagination=NSPrintingPaginationModeFit;info.verticalPagination=NSPrintingPaginationModeAutomatic;
    CGFloat contentWidth=info.paperSize.width-info.leftMargin-info.rightMargin;
    NSTextView *view=[[NSTextView alloc] initWithFrame:NSMakeRect(0,0,contentWidth,1)];view.editable=NO;view.selectable=YES;view.font=[NSFont userFixedPitchFontOfSize:10] ?: [NSFont monospacedSystemFontOfSize:10 weight:NSFontWeightRegular];view.string=text;view.textContainer.containerSize=NSMakeSize(contentWidth,CGFLOAT_MAX);view.textContainer.widthTracksTextView=YES;view.verticallyResizable=YES;view.horizontallyResizable=NO;
    [view.layoutManager ensureLayoutForTextContainer:view.textContainer];
    CGFloat contentHeight=MAX(1,NSMaxY([view.layoutManager usedRectForTextContainer:view.textContainer]));view.frame=NSMakeRect(0,0,contentWidth,contentHeight);
    NSData *pdf=[NSMutableData data];NSPrintOperation *operation=[NSPrintOperation PDFOperationWithView:view insideRect:view.bounds toData:(NSMutableData *)pdf printInfo:info];
    NSError *error=nil;BOOL printed=operation&&[operation runOperation];
    if(!printed||![pdf writeToURL:panel.URL options:NSDataWritingAtomic error:&error]){NSAlert *alert=[NSAlert new];alert.messageText=L(@"native.exportPdfFailed",@"Could not export PDF");alert.informativeText=error.localizedDescription ?: L(@"native.pdfFailed",@"Failed to generate PDF");[alert runModal];}
}
- (NSMenu *)menuForEvent:(NSEvent *)event {
    if(!_surface)return nil;
    [self.window makeFirstResponder:self];
    NSMenu *menu=[NSMenu new];menu.autoenablesItems=NO;
    [self mouseMoved:event];
    BOOL isDir=NO;NSString *path=[self pathUnderMouse:event isDir:&isDir];
    if(path){
        NSArray *entries=isDir?@[@[L(@"native.revealInFinder",@"Show in Finder"),@"revealPath:"],@[L(@"native.copyPath",@"Copy Path"),@"copyPath:"]]
            :@[@[L(@"native.openInPreview",@"Open in HiGhostty Preview"),@"previewPath:"],@[L(@"native.quickLook",@"Quick Look"),@"quickLookPath:"],@[L(@"native.openWithDefault",@"Open with Default App"),@"openPath:"],@[L(@"native.revealInFinder",@"Show in Finder"),@"revealPath:"],@[L(@"native.copyPath",@"Copy Path"),@"copyPath:"]];
        for(NSArray *entry in entries){NSMenuItem *item=[[NSMenuItem alloc] initWithTitle:entry[0] action:NSSelectorFromString(entry[1]) keyEquivalent:@""];item.target=self;item.representedObject=path;[menu addItem:item];}
        [menu addItem:NSMenuItem.separatorItem];
    }
    for(NSArray *entry in @[@[L(@"native.copy",@"Copy"),NSStringFromSelector(@selector(copy:))],@[L(@"native.paste",@"Paste"),NSStringFromSelector(@selector(paste:))],@[L(@"native.selectAll",@"Select All"),NSStringFromSelector(@selector(selectAll:))],@[L(@"native.clearScreen",@"Clear Screen"),NSStringFromSelector(@selector(clearScreen:))]]){
        NSMenuItem *item=[[NSMenuItem alloc] initWithTitle:entry[0] action:NSSelectorFromString(entry[1]) keyEquivalent:@""];item.target=self;[menu addItem:item];
    }
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *export=[[NSMenuItem alloc] initWithTitle:L(@"native.export",@"Export Contents") action:nil keyEquivalent:@""];
    NSMenu *submenu=[NSMenu new];NSMenuItem *markdown=[[NSMenuItem alloc] initWithTitle:@"Markdown…" action:@selector(exportAsMarkdown:) keyEquivalent:@""];markdown.target=self;[submenu addItem:markdown];NSMenuItem *pdf=[[NSMenuItem alloc] initWithTitle:@"PDF…" action:@selector(exportAsPDF:) keyEquivalent:@""];pdf.target=self;[submenu addItem:pdf];export.submenu=submenu;[menu addItem:export];
    return menu;
}
// 查游標下的連結目標，不需要使用者按 ⌘（Claude CLI 等 TUI 的 OSC 8 連結，畫面上只有標籤、看不到路徑）。
// Ghostty 只在 ⌘ 按住時查連結，程式接管滑鼠時還要加 ⇧ 才查；座標沒變的移動會被忽略，所以先移出畫面再移回。
// MOUSE_OVER_LINK 在 mouse_pos 內同步回呼，返回時 hoverLink 已更新。
- (NSString *)linkAtEvent:(NSEvent *)event {
    NSPoint p=[self convertPoint:event.locationInWindow fromView:nil];
    ghostty_input_mods_e probe=ghostty_surface_mouse_captured(_surface)?(GHOSTTY_MODS_SUPER|GHOSTTY_MODS_SHIFT):GHOSTTY_MODS_SUPER;
    ghostty_input_mods_e actual=mods(event.modifierFlags);
    self.hoverLink=nil;
    ghostty_surface_mouse_pos(_surface,-10,-10,probe);
    ghostty_surface_mouse_pos(_surface,p.x,p.y,probe);
    NSString *link=self.hoverLink;
    ghostty_surface_mouse_pos(_surface,-10,-10,actual);
    ghostty_surface_mouse_pos(_surface,p.x,p.y,actual);
    self.hoverLink=nil;
    return link;
}
// 右鍵處的路徑：依序試已知的 hover 連結、選取內容、游標下的連結目標、游標下的字，第一個解析得到存在路徑的勝出
// （殘留一段無關選取時，在別處的路徑上右鍵仍有效）。
- (NSString *)pathUnderMouse:(NSEvent *)event isDir:(BOOL *)isDir {
    NSString *path=HGResolveTerminalPath(self.hoverLink,self.cwd,isDir);
    if(!path&&ghostty_surface_has_selection(_surface))path=HGResolveTerminalPath(self.accessibilitySelectedText,self.cwd,isDir);
    if(!path)path=HGResolveTerminalPath([self linkAtEvent:event],self.cwd,isDir);
    if(path)return path;
    // quicklook_word 一律取游標下的字（不看選取）。
    ghostty_text_s text={0};if(!ghostty_surface_quicklook_word(_surface,&text))return nil;
    NSString *word=[[NSString alloc] initWithBytes:text.text length:text.text_len encoding:NSUTF8StringEncoding];
    ghostty_surface_free_text(_surface,&text);
    return HGResolveTerminalPath(word,self.cwd,isDir);
}
- (void)previewPath:(NSMenuItem *)sender { emit(_owner,@{@"type":@"open-path",@"id":self.identifier,@"path":sender.representedObject}); }
// Quick Look／打開／Finder 沿用檔案面板的實作（files.m）。只轉送 quicklook-closed（檔案面板靠它重設 Quick Look 狀態），
// 丟掉 quicklook-key，方向鍵才不會去移動檔案面板的選取。
- (void)filesCommand:(NSString *)op path:(NSString *)path {
    NSString *owner=_owner;
    NSDictionary *result=HGFilesCommand(self.window,@{@"op":op,@"paths":@[path]},^(NSDictionary *event){if([event[@"type"] isEqualToString:@"quicklook-closed"])emit(owner,event);});
    if(result[@"error"])emit(_owner,@{@"type":@"warning",@"message":result[@"error"]});
}
- (void)quickLookPath:(NSMenuItem *)sender { [self filesCommand:@"files-quicklook" path:sender.representedObject]; }
- (void)openPath:(NSMenuItem *)sender { [self filesCommand:@"files-open" path:sender.representedObject]; }
- (void)revealPath:(NSMenuItem *)sender { [self filesCommand:@"files-reveal" path:sender.representedObject]; }
- (void)copyPath:(NSMenuItem *)sender { [NSPasteboard.generalPasteboard clearContents];[NSPasteboard.generalPasteboard setString:sender.representedObject forType:NSPasteboardTypeString]; }
- (void)clearScreen:(id)sender { [self runBinding:"clear_screen"]; }
- (NSRange)accessibilitySelectedTextRange { return self.selectedRange; }
- (NSString *)accessibilitySelectedText {
    ghostty_text_s text={0};if(!_surface||!ghostty_surface_read_selection(_surface,&text))return @"";
    NSString *value=[[NSString alloc] initWithBytes:text.text length:text.text_len encoding:NSUTF8StringEncoding] ?: @"";
    ghostty_surface_free_text(_surface,&text);return value;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)becomeFirstResponder {
    if (_surface) ghostty_surface_set_focus(_surface,true);
    if(copyOnClear!=self)copyOnClear=_surface&&ghostty_surface_has_selection(_surface)?nil:self;
    lastWindow=_owner;
    emit(_owner,@{@"type":@"focus",@"id":self.identifier});
    return YES;
}
- (BOOL)resignFirstResponder { if (_surface) ghostty_surface_set_focus(_surface,false); [self unmarkText]; return YES; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self syncSize]; }
- (void)viewDidChangeBackingProperties { [super viewDidChangeBackingProperties]; [self syncSize]; }
- (void)setFrameSize:(NSSize)size { [super setFrameSize:size]; [self syncSize]; }
- (void)syncSize {
    if (!_surface) return;
    // libghostty installs its own layer and sets contentsScale only once, at surface
    // creation. AppKit never updates a host-provided layer, so after the window moves
    // to a display with a different scale the stale value makes the rendered frame
    // display magnified (or shrunk). Keep it in sync like Ghostty.app does.
    CGFloat layerScale=self.window.backingScaleFactor ?: 1;
    if (self.layer && self.layer.contentsScale!=layerScale) {
        [CATransaction begin];[CATransaction setDisableActions:YES];
        self.layer.contentsScale=layerScale;
        [CATransaction commit];
    }
    if (self.hidden || self.bounds.size.width < 1 || self.bounds.size.height < 1) return;
    NSSize backingSize=[self convertSizeToBacking:self.bounds.size];
    double scaleX=backingSize.width/self.bounds.size.width;
    double scaleY=backingSize.height/self.bounds.size.height;
    if(!isfinite(scaleX)||scaleX<=0)scaleX=1;
    if(!isfinite(scaleY)||scaleY<=0)scaleY=1;
    ghostty_surface_set_content_scale(_surface,scaleX,scaleY);
    ghostty_surface_set_size(_surface,(uint32_t)lround(backingSize.width),(uint32_t)lround(backingSize.height));
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_tracking) [self removeTrackingArea:_tracking];
    _tracking=[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved|NSTrackingMouseEnteredAndExited|NSTrackingActiveInKeyWindow|NSTrackingInVisibleRect owner:self userInfo:nil];
    [self addTrackingArea:_tracking];
}
- (void)drawRect:(NSRect)rect { if (_surface) ghostty_surface_refresh(_surface); }
- (void)sendKey:(NSEvent *)event action:(ghostty_input_action_e)action text:(NSString *)text composing:(BOOL)composing translationFlags:(NSEventModifierFlags)translationFlags {
    if (!_surface) return;
    ghostty_input_key_s key=keyEvent(event,action);
    key.composing=composing;
    const char *utf8=text.UTF8String;
    if (utf8 && text.length) {
        unichar first=[text characterAtIndex:0];
        if(first>=0x20&&first!=0x7f&&!(first>=0xF700&&first<=0xF8FF))key.text=utf8;
    }
    key.consumed_mods=mods(translationFlags) & ~(GHOSTTY_MODS_CTRL|GHOSTTY_MODS_SUPER);
    BOOL result=ghostty_surface_key(_surface,key);
    HG_INPUT_TRACE(@"surface-key",event,text,result);
}
// An exception escaping an input handler unwinds into tao's Rust sendEvent: frame and aborts the app.
- (void)reportInputException:(NSException *)exception {
    emit(_owner,@{@"type":@"warning",@"message":[NSString stringWithFormat:@"鍵盤輸入失敗：%@ %@",exception.name,exception.reason]});
}
- (void)keyDown:(NSEvent *)event {
    @try {
        [self handleKeyDown:event];
        // 舊選取還在（⌘ 組合鍵、不清除選取的按鍵或設定）就繼續跳過，下一個按鍵才不會又複製它。
        if(_surface&&!ghostty_surface_has_selection(_surface))copyOnClear=self;
    }
    @catch(NSException *exception) { [self reportInputException:exception]; }
}
- (void)syncPreedit:(BOOL)clearIfNeeded {
    if (!_surface) return;
    if (_marked.length) {
        const char *utf8=_marked.string.UTF8String;
        ghostty_surface_preedit(_surface,utf8,[_marked.string lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
    } else if (clearIfNeeded) {
        ghostty_surface_preedit(_surface,NULL,0);
    }
}
- (void)handleKeyDown:(NSEvent *)event {
    HG_INPUT_TRACE(@"key-down",event,nil,YES);
    if (!_surface) {
        [self interpretKeyEvents:@[event]];
        HG_INPUT_TRACE(@"key-down-no-surface",event,nil,NO);
        return;
    }
    // 選取不即時複製；打字會清除選取，所以先複製。Esc 只清除、不複製；⌘ 組合（⌘C／⌘V）自己處理。
    if(event.keyCode==53&&!(event.modifierFlags&(NSEventModifierFlagCommand|NSEventModifierFlagControl|NSEventModifierFlagOption|NSEventModifierFlagShift))&&!self.hasMarkedText&&ghostty_surface_has_selection(_surface)) {
        // Esc 只清除選取、不複製也不送給程式（送出去會讓 shell／TUI 進入奇怪狀態）。沒有 clear_selection，借用不移動的左鍵點擊清除。
        ghostty_surface_mouse_button(_surface,GHOSTTY_MOUSE_PRESS,GHOSTTY_MOUSE_LEFT,0);
        ghostty_surface_mouse_button(_surface,GHOSTTY_MOUSE_RELEASE,GHOSTTY_MOUSE_LEFT,0);
        return;
    }
    if(event.keyCode!=53&&!(event.modifierFlags&NSEventModifierFlagCommand))[self copySelectionBeforeClear];
    BOOL markedBefore=self.hasMarkedText;
    NSString *layoutBefore=markedBefore?nil:keyboardLayoutID();
    ghostty_input_action_e action=event.isARepeat?GHOSTTY_ACTION_REPEAT:GHOSTTY_ACTION_PRESS;
    ghostty_input_mods_e translated=ghostty_surface_key_translation_mods(_surface,mods(event.modifierFlags));
    NSEventModifierFlags flags=event.modifierFlags;
    const NSEventModifierFlags bits[]={NSEventModifierFlagShift,NSEventModifierFlagControl,NSEventModifierFlagOption,NSEventModifierFlagCommand};
    const int values[]={GHOSTTY_MODS_SHIFT,GHOSTTY_MODS_CTRL,GHOSTTY_MODS_ALT,GHOSTTY_MODS_SUPER};
    for(int i=0;i<4;i++) { if(translated&values[i]) flags|=bits[i]; else flags&=~bits[i]; }
    NSEvent *translationEvent=event;
    if(flags!=event.modifierFlags) {
        translationEvent=[NSEvent keyEventWithType:event.type location:event.locationInWindow modifierFlags:flags timestamp:event.timestamp windowNumber:event.windowNumber context:nil characters:[event charactersByApplyingModifiers:flags] ?: @"" charactersIgnoringModifiers:event.charactersIgnoringModifiers ?: @"" isARepeat:event.isARepeat keyCode:event.keyCode] ?: event;
    }
    NSMutableArray<NSString *> *previousKeyTexts=activeKeyTexts;
    activeKeyTexts=[NSMutableArray array];
    self.hasLastPerformKeyEvent=NO;
    self.sawCommand=NO;
    @try {
        // 與 interpretKeyEvents: 相同的路徑，但取得「輸入法或按鍵綁定有沒有處理」的結果。
        // 用輸入法時交給它原始事件：⌥ 當 Alt 時 translationEvent 是拿掉 ⌥ 重建的事件，
        // handleEvent: 不會把它送進輸入法，輸入法也看不到 ⌥（HiIme 用 ⌥數字選建議）。
        BOOL ime=inputSourceIsInputMethod();
        BOOL altTranslated=translationEvent!=event;
        NSTextInputContext *context=self.inputContext;
        BOOL handled=NO;
        if(context) handled=[context handleEvent:ime?event:translationEvent];
        else [self interpretKeyEvents:@[translationEvent]];
        NSArray<NSString *> *texts=[activeKeyTexts copy];
        // 輸入法沒吃、系統照預設插入 ⌥ 字元（例如 ⌥1 的「¡」）：當作沒有文字，照原本送 Alt＋鍵。
        BOOL defaultOptionText=ime && altTranslated && texts.count==1 && [texts[0] isEqualToString:(event.characters ?: @"")];
        if(defaultOptionText) texts=@[];
        HG_INPUT_TRACE(@"interpret",event,texts.lastObject,YES);
        NSString *layoutAfter=keyboardLayoutID();
        if(!markedBefore && ![(layoutBefore ?: @"") isEqualToString:(layoutAfter ?: @"")]) {
            HG_INPUT_TRACE(@"input-source-changed",event,texts.lastObject,NO);
            return;
        }
        [self syncPreedit:markedBefore];
        // 輸入法吃掉按鍵，但沒送出文字、沒組字、也沒交回指令（例如 HiIme 用 ⌥數字、Esc 操作建議浮窗）：
        // 不送給終端機，否則 shell 會收到 Esc＋數字或 Esc。⌘／⌃ 組合與單純鍵盤配置維持原本流程。
        if(handled && !texts.count && !defaultOptionText && !self.sawCommand && !markedBefore && !self.hasMarkedText
           && !(event.modifierFlags&(NSEventModifierFlagCommand|NSEventModifierFlagControl))
           && inputSourceIsInputMethod()) {
            HG_INPUT_TRACE(@"ime-consumed",event,nil,YES);
            return;
        }
        if(texts.count && (event.keyCode==kVK_Tab||event.keyCode==kVK_Delete||(ime&&altTranslated))) {
            // 輸入法在 Tab／Backspace 期間送出文字（例如帶入 AI 建議）：Ghostty 對這兩個鍵會丟掉附帶的文字
            // （Tab 只送 \t、Backspace 什麼都不送），所以改成直接送文字，不送這個鍵。
            // ⌥ 當 Alt 的按鍵也一樣：附帶文字會被加上 Esc 前綴（Alt），輸入法送出的文字要原樣送。
            for(NSString *text in texts) {
                ghostty_surface_text(_surface,text.UTF8String,[text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
                HG_INPUT_TRACE(@"insert-text-instead-of-key",event,text,YES);
            }
        } else if(texts.count) {
            for(NSString *text in texts) [self sendKey:event action:action text:text composing:NO translationFlags:flags];
        } else {
            [self sendKey:event action:action text:ghosttyCharacters(translationEvent) composing:self.hasMarkedText||markedBefore translationFlags:flags];
        }
    } @finally {
        activeKeyTexts=previousKeyTexts;
    }
}
- (void)copySelectionBeforeClear {
    @try { if(copyOnClear==self&&_surface&&ghostty_surface_has_selection(_surface))ghostty_surface_binding_action(_surface,"copy_to_clipboard",strlen("copy_to_clipboard")); }
    @catch(NSException *exception) { [self reportInputException:exception]; }
}
- (void)runBinding:(const char *)action {
    @try { if(_surface)ghostty_surface_binding_action(_surface,action,strlen(action)); }
    @catch(NSException *exception) { emit(_owner,@{@"type":@"warning",@"message":[NSString stringWithFormat:@"終端動作失敗：%@ %@",exception.name,exception.reason]}); }
}
- (void)paste:(id)sender { [self runBinding:"paste_from_clipboard"]; }
- (void)pasteAsPlainText:(id)sender { [self paste:sender]; }
- (void)copy:(id)sender { [self runBinding:"copy_to_clipboard"]; }
- (void)selectAll:(id)sender { [self runBinding:"select_all"]; }
- (void)find:(id)sender { [self runBinding:"start_search"]; }
- (BOOL)validateUserInterfaceItem:(id<NSValidatedUserInterfaceItem>)item { return _surface!=NULL; }
- (void)keyUp:(NSEvent *)event {
    @try { [self sendKey:event action:GHOSTTY_ACTION_RELEASE text:nil composing:NO translationFlags:event.modifierFlags]; }
    @catch(NSException *exception) { [self reportInputException:exception]; }
}
- (void)flagsChanged:(NSEvent *)event {
    @try { [self handleFlagsChanged:event]; }
    @catch(NSException *exception) { [self reportInputException:exception]; }
}
- (void)handleFlagsChanged:(NSEvent *)event {
    ghostty_input_mods_e mod=0;
    switch(event.keyCode){
        case 0x39:mod=GHOSTTY_MODS_CAPS;break;
        case 0x38:case 0x3C:mod=GHOSTTY_MODS_SHIFT;break;
        case 0x3B:case 0x3E:mod=GHOSTTY_MODS_CTRL;break;
        case 0x3A:case 0x3D:mod=GHOSTTY_MODS_ALT;break;
        case 0x37:case 0x36:mod=GHOSTTY_MODS_SUPER;break;
        default:return;
    }
    ghostty_input_mods_e active=mods(event.modifierFlags);
    ghostty_input_action_e action=GHOSTTY_ACTION_RELEASE;
    if(active&mod){
        BOOL sidePressed=YES;
        switch(event.keyCode){
            case 0x3C:sidePressed=(event.modifierFlags&NX_DEVICERSHIFTKEYMASK)!=0;break;
            case 0x3E:sidePressed=(event.modifierFlags&NX_DEVICERCTLKEYMASK)!=0;break;
            case 0x3D:sidePressed=(event.modifierFlags&NX_DEVICERALTKEYMASK)!=0;break;
            case 0x36:sidePressed=(event.modifierFlags&NX_DEVICERCMDKEYMASK)!=0;break;
            default:break;
        }
        if(sidePressed)action=GHOSTTY_ACTION_PRESS;
    }
    // While composing, swallow presses but still forward releases so Ghostty never keeps a stuck modifier.
    if(self.hasMarkedText&&action==GHOSTTY_ACTION_PRESS)return;
    [self sendKey:event action:action text:nil composing:NO translationFlags:event.modifierFlags];
}
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    @try { return [self handleKeyEquivalent:event]; }
    @catch(NSException *exception) { [self reportInputException:exception]; return NO; }
}
- (BOOL)handleKeyEquivalent:(NSEvent *)event {
    if(!_surface||event.type!=NSEventTypeKeyDown||self.window.firstResponder!=self)return NO;
    ghostty_input_key_s key=keyEvent(event,GHOSTTY_ACTION_PRESS);
    NSString *text=event.characters;
    if(text.length) key.text=text.UTF8String;
    if(ghostty_surface_key_is_binding(_surface,key,NULL)) {
        HG_INPUT_TRACE(@"key-binding",event,text,YES);
        [self keyDown:event];
        return YES;
    }
    NSString *equivalent=nil;
    NSString *unmodified=event.charactersIgnoringModifiers;
    if([unmodified isEqualToString:@"\r"]){
        if(!(event.modifierFlags&NSEventModifierFlagControl))return NO;
        equivalent=@"\r";
    }else if([unmodified isEqualToString:@"/"]){
        NSEventModifierFlags other=event.modifierFlags&(NSEventModifierFlagShift|NSEventModifierFlagCommand|NSEventModifierFlagOption);
        if(!(event.modifierFlags&NSEventModifierFlagControl)||other)return NO;
        equivalent=@"_";
    }else{
        if(event.timestamp==0)return NO;
        if(!(event.modifierFlags&(NSEventModifierFlagCommand|NSEventModifierFlagControl))){self.hasLastPerformKeyEvent=NO;return NO;}
        if(self.hasLastPerformKeyEvent){
            BOOL same=self.lastPerformKeyEvent==event.timestamp;
            self.hasLastPerformKeyEvent=NO;
            if(!same)return NO;
            equivalent=event.characters ?: @"";
        }else{
            self.lastPerformKeyEvent=event.timestamp;
            self.hasLastPerformKeyEvent=YES;
            return NO;
        }
    }
    NSEvent *finalEvent=[NSEvent keyEventWithType:NSEventTypeKeyDown location:event.locationInWindow modifierFlags:event.modifierFlags timestamp:event.timestamp windowNumber:event.windowNumber context:nil characters:equivalent charactersIgnoringModifiers:equivalent isARepeat:event.isARepeat keyCode:event.keyCode];
    if(finalEvent)[self keyDown:finalEvent];
    HG_INPUT_TRACE(@"key-equivalent",event,text,finalEvent!=nil);
    return finalEvent!=nil;
}
- (void)insertText:(id)string { [self insertText:string replacementRange:NSMakeRange(NSNotFound,0)]; }
- (void)insertText:(id)string replacementRange:(NSRange)range {
    @try { [self handleInsertText:string]; }
    @catch(NSException *exception) { [self reportInputException:exception]; }
}
- (void)handleInsertText:(id)string {
    if(!NSApp.currentEvent)return;
    // Input methods may reuse and clear the attributed string after this call
    // returns, and -string is its live backing store, so keep a snapshot.
    NSString *text=[string isKindOfClass:NSAttributedString.class]?[[string string] copy]:([string isKindOfClass:NSString.class]?[string copy]:nil);
    if(!text)return;
    if (activeKeyTexts) {
        [activeKeyTexts addObject:text];
        HG_INPUT_TRACE(@"insert-text-accumulated",NSApp.currentEvent,text,YES);
    } else if (_surface) {
        ghostty_surface_text(_surface,text.UTF8String,[text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
        HG_INPUT_TRACE(@"insert-text-raw",NSApp.currentEvent,text,YES);
    }
    [self unmarkText];
}
- (void)setMarkedText:(id)string selectedRange:(NSRange)selection replacementRange:(NSRange)range {
    @try { [self handleMarkedText:string]; }
    @catch(NSException *exception) { [self reportInputException:exception]; }
}
- (void)handleMarkedText:(id)string {
    _marked=[string isKindOfClass:NSAttributedString.class]?[[NSMutableAttributedString alloc] initWithAttributedString:string]:[[NSMutableAttributedString alloc] initWithString:string];
    if(!activeKeyTexts && _surface)ghostty_surface_preedit(_surface,_marked.string.UTF8String,[_marked.string lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
    HG_INPUT_TRACE(@"set-marked-text",NSApp.currentEvent,_marked.string,YES);
}
- (void)unmarkText { _marked=[[NSMutableAttributedString alloc] initWithString:@""]; if(_surface)ghostty_surface_preedit(_surface,NULL,0); }
- (BOOL)hasMarkedText { return _marked.length>0; }
- (NSRange)markedRange { return self.hasMarkedText?NSMakeRange(0,_marked.length):NSMakeRange(NSNotFound,0); }
- (NSRange)selectedRange { ghostty_text_s text={0}; if(_surface && ghostty_surface_read_selection(_surface,&text)){NSRange r=NSMakeRange(text.offset_start,text.offset_len);ghostty_surface_free_text(_surface,&text);return r;}return NSMakeRange(NSNotFound,0); }
- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText { return @[]; }
- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range actualRange:(NSRangePointer)actual {
    ghostty_text_s text={0}; if(!_surface || !ghostty_surface_read_selection(_surface,&text))return nil;
    NSString *value=[[NSString alloc] initWithBytes:text.text length:text.text_len encoding:NSUTF8StringEncoding] ?: @"";
    if(actual)*actual=NSMakeRange(text.offset_start,text.offset_len);
    ghostty_surface_free_text(_surface,&text);return [[NSAttributedString alloc] initWithString:value];
}
- (NSUInteger)characterIndexForPoint:(NSPoint)point { return 0; }
- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actual {
    double x=0,y=0,w=0,h=0;if(_surface)ghostty_surface_ime_point(_surface,&x,&y,&w,&h);
    if(actual)*actual=self.markedRange;
    // ime_point 的 y 是游標格的底邊；此 view 為 flipped，要減去 h 才是頂邊。
    NSRect rect=[self convertRect:NSMakeRect(x,y-h,w,h) toView:nil];return [self.window convertRectToScreen:rect];
}
- (void)doCommandBySelector:(SEL)selector {
    @try { [self handleCommand:selector]; }
    @catch(NSException *exception) { [self reportInputException:exception]; }
}
- (void)handleCommand:(SEL)selector {
    self.sawCommand=YES;
    NSEvent *current=NSApp.currentEvent;
    if(self.hasLastPerformKeyEvent&&current&&self.lastPerformKeyEvent==current.timestamp){
        [NSApp sendEvent:current];
        return;
    }
    if(!_surface)return;
    if(selector==@selector(moveToBeginningOfDocument:))[self runBinding:"scroll_to_top"];
    else if(selector==@selector(moveToEndOfDocument:))[self runBinding:"scroll_to_bottom"];
}
- (void)mouseMoved:(NSEvent *)event {
    @try {
        if(!_surface)return;
        NSPoint p=[self convertPoint:event.locationInWindow fromView:nil];
        // tracking area 涵蓋整個 view（含洞）。純移動落在洞內屬於上面的浮層或浮動終端機；拖曳與按鍵事件照送，選取才不會中斷。
        if(event.type==NSEventTypeMouseMoved||event.type==NSEventTypeMouseEntered){
            BOOL covered=[self inCutout:p];
            // first responder 在滑鼠不在它上面時也會收到 mouseMoved，所以要另外確認範圍。
            [self updatePointerInside:!covered&&NSPointInRect(p,self.bounds) event:event];
            if(covered)return;
        }
        ghostty_surface_mouse_pos(_surface,p.x,p.y,mods(event.modifierFlags));
    } @catch(NSException *exception) { [self reportInputException:exception]; }
}
- (void)updatePointerInside:(BOOL)inside event:(NSEvent *)event {
    if(inside==self.pointerInside)return;
    self.pointerInside=inside;
    if(!inside){
        // 直接移到另一個終端機時由它負責狀態與游標；兩邊事件的先後不固定，這裡再送 NO 會蓋掉它的 YES。
        NSView *content=self.window.contentView;
        NSView *hit=[content hitTest:[content.superview convertPoint:event.locationInWindow fromView:nil]];
        if(hit!=self&&[hit isKindOfClass:HGSurface.class])return;
    }
    emit(_owner,@{@"type":@"pointer-terminal",@"on":@(inside)});
    [NSCursor.arrowCursor set];
}
- (void)mouseDragged:(NSEvent *)event { [self mouseMoved:event]; }
- (void)rightMouseDragged:(NSEvent *)event { [self mouseMoved:event]; }
- (void)otherMouseDragged:(NSEvent *)event { [self mouseMoved:event]; }
- (void)mouseEntered:(NSEvent *)event {
    self.pointerInside=NO; // view 在滑鼠底下被隱藏時不一定有 exited
    [self mouseMoved:event];
}
- (void)mouseExited:(NSEvent *)event {
    @try { [self updatePointerInside:NO event:event]; }
    @catch(NSException *exception) { [self reportInputException:exception]; }
}
- (void)mouseButton:(NSEvent *)event pressed:(BOOL)pressed {
    @try { [self handleMouseButton:event pressed:pressed]; }
    @catch(NSException *exception) { [self reportInputException:exception]; }
}
- (void)handleMouseButton:(NSEvent *)event pressed:(BOOL)pressed {
    if(!_surface)return;
    if(pressed)[self.window makeFirstResponder:self];
    if(pressed&&event.buttonNumber==0){
        [self copySelectionBeforeClear]; // 點擊會取消選取：取消時才複製
        copyOnClear=self;
    }
    [self mouseMoved:event];
    ghostty_input_mouse_button_e button=event.buttonNumber==0?GHOSTTY_MOUSE_LEFT:event.buttonNumber==1?GHOSTTY_MOUSE_RIGHT:event.buttonNumber==2?GHOSTTY_MOUSE_MIDDLE:GHOSTTY_MOUSE_UNKNOWN;
    ghostty_surface_mouse_button(_surface,pressed?GHOSTTY_MOUSE_PRESS:GHOSTTY_MOUSE_RELEASE,button,mods(event.modifierFlags));
}
- (void)mouseDown:(NSEvent *)event { [self mouseButton:event pressed:YES]; }
- (void)mouseUp:(NSEvent *)event { [self mouseButton:event pressed:NO]; }
- (void)otherMouseDown:(NSEvent *)event { [self mouseButton:event pressed:YES]; }
- (void)otherMouseUp:(NSEvent *)event { [self mouseButton:event pressed:NO]; }
- (void)scrollWheel:(NSEvent *)event {
    if(!_surface)return;
    int momentum=0;
    switch(event.momentumPhase){case NSEventPhaseBegan:momentum=GHOSTTY_MOUSE_MOMENTUM_BEGAN;break;case NSEventPhaseChanged:momentum=GHOSTTY_MOUSE_MOMENTUM_CHANGED;break;case NSEventPhaseEnded:momentum=GHOSTTY_MOUSE_MOMENTUM_ENDED;break;default:break;}
    ghostty_surface_mouse_scroll(_surface,event.scrollingDeltaX,event.scrollingDeltaY,(event.hasPreciseScrollingDeltas?1:0)|(momentum<<1));
}
@end

static NSString *processName(struct proc_bsdinfo info) { return str(info.pbi_name[0]?info.pbi_name:info.pbi_comm); }
// Idle background processes (e.g. dotnet build servers) outlive their command
// on purpose. They are not user jobs, so they must not trigger the close
// confirmation; they stay in `pids` and are still killed. The rules come from
// src/prompt-rules.json via the "idle-rules" op: {name, args?} where name is the
// exact process name and every arg must appear in the command line.
static NSArray<NSDictionary *> *idleRules = nil;
static NSString *processArgs(int pid) {
    int mib[3]={CTL_KERN,KERN_PROCARGS2,pid};size_t size=0;
    if(sysctl(mib,3,NULL,&size,NULL,0)!=0||size<=sizeof(int))return @"";
    char *buffer=malloc(size);if(!buffer)return @"";
    NSString *args=@"";
    if(sysctl(mib,3,buffer,&size,NULL,0)==0)args=[[NSString alloc] initWithBytes:buffer+sizeof(int) length:size-sizeof(int) encoding:NSUTF8StringEncoding]?:@"";
    free(buffer);return args;
}
static BOOL idleProcess(int pid, NSString *name) {
    NSString *args=nil;
    for(NSDictionary *rule in idleRules){
        if(![rule[@"name"] isEqualToString:name])continue;
        NSArray *need=rule[@"args"];if(![need isKindOfClass:[NSArray class]]||!need.count)return YES;
        if(!args)args=processArgs(pid);
        BOOL all=YES;for(id item in need)if(![item isKindOfClass:[NSString class]]||![args containsString:item]){all=NO;break;}
        if(all)return YES;
    }
    return NO;
}
static int32_t shellPid(HGSurface *surface) {
    if(!surface.surface)return 0;
    int32_t pid=highostty_surface_pid(surface.surface);struct proc_bsdinfo root={0};
    if(pid<=0||proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&root,sizeof(root))!=sizeof(root))return 0;
    uint64_t started=root.pbi_start_tvsec*1000000ULL+root.pbi_start_tvusec;
    if(!surface.rootPid){surface.rootPid=pid;surface.rootStart=started;}
    if(surface.rootStart!=started)return 0;
    if(surface.primaryPid){struct proc_bsdinfo shell={0};if(proc_pidinfo(surface.primaryPid,PROC_PIDTBSDINFO,0,&shell,sizeof(shell))==sizeof(shell)&&shell.pbi_start_tvsec*1000000ULL+shell.pbi_start_tvusec==surface.primaryStart)return surface.primaryPid;return 0;}
    BOOL login=[processName(root) isEqualToString:@"login"];
    int32_t candidate=login?(int32_t)root.e_tpgid:pid;
    struct proc_bsdinfo info={0};
    if(login){
        pid_t children[64]={0};int bytes=proc_listpids(PROC_PPID_ONLY,(uint32_t)pid,children,sizeof(children));
        for(int index=0;index<bytes/(int)sizeof(pid_t)&&index<64;index++){struct proc_bsdinfo child={0};if(children[index]>0&&proc_pidinfo(children[index],PROC_PIDTBSDINFO,0,&child,sizeof(child))==sizeof(child)&&[@[@"zsh",@"bash",@"fish",@"sh",@"nu",@"elvish",@"tcsh",@"csh"] containsObject:processName(child)]){candidate=children[index];break;}}
    }
    if(candidate>0&&proc_pidinfo(candidate,PROC_PIDTBSDINFO,0,&info,sizeof(info))==sizeof(info)&&[@[@"zsh",@"bash",@"fish",@"sh",@"nu",@"elvish",@"tcsh",@"csh"] containsObject:processName(info)]&&(candidate==pid||info.pbi_ppid==(uint32_t)pid)){
        surface.primaryPid=candidate;surface.primaryStart=info.pbi_start_tvsec*1000000ULL+info.pbi_start_tvusec;return candidate;
    }
    return pid;
}
static HGSurface *focused(NSString *owner) {
    NSWindow *window=windows[owner ?: lastWindow];
    if([window.firstResponder isKindOfClass:HGSurface.class])return (HGSurface *)window.firstResponder;
    for(HGSurface *surface in surfaces.allValues)if([surface.owner isEqualToString:owner ?: lastWindow]&&!surface.hidden&&!surface.suspended)return surface;
    return nil;
}
// 引擎每放一則訊息就會從任意執行緒呼叫一次；一次 tick 會處理全部訊息，已排好就不重複排，否則大量訊息時會堆出數百萬個 block。
static atomic_bool tickScheduled;
static void wakeup(void *data) {
    if(atomic_exchange(&tickScheduled,true))return;
    // 先清旗標再 tick：之後才放進來的訊息會重新排一次，不會漏掉。
    dispatch_async(dispatch_get_main_queue(),^{atomic_store(&tickScheduled,false);if(engine&&!shuttingDown)ghostty_app_tick(engine);});
}
static void clipboardFailed(HGSurface *surface,NSException *exception) {
    emit(surface.owner,@{@"type":@"warning",@"message":[NSString stringWithFormat:@"剪貼簿存取失敗：%@ %@",exception.name,exception.reason]});
}
// 只提供純文字。回傳 STARTED 以外的值時引擎會自己釋放 state；呼叫 complete 之後 state 歸引擎所有，不可再碰，也只能回 STARTED。
static ghostty_clipboard_read_result_e readClipboard(void *data,ghostty_clipboard_e clipboard,void *state,const char *const *mimes,size_t mimeCount,bool list) {
    HGSurface *surface=(__bridge HGSurface *)data;
    NSData *text=nil;BOOL wantsText=NO;
    @try {
        if(!surface.surface||clipboard==GHOSTTY_CLIPBOARD_PRIMARY)return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED;
        for(size_t i=0;i<mimeCount;i++)if(strcmp(mimes[i],"text/plain")==0)wantsText=YES;
        if(wantsText||list)text=[[NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString] dataUsingEncoding:NSUTF8StringEncoding];
    } @catch(NSException *exception) {clipboardFailed(surface,exception);return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED;}
    if(!text&&!list)return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE;
    const char *type="text/plain";
    ghostty_clipboard_content_s content={.mime=type,.data=text.bytes ?: "",.len=text.length}; // 空 NSData 的 bytes 是 NULL，引擎不接受
    ghostty_clipboard_complete_s complete={.contents=&content,.contents_len=wantsText&&text?1:0,.available=&type,.available_len=list&&text?1:0};
    ghostty_surface_complete_clipboard_request(surface.surface,&complete,state); // 需要確認時會同步呼叫 confirmClipboard
    return GHOSTTY_CLIPBOARD_READ_STARTED;
}
// 貼上確認框的預覽：前 5 行、每行 80 字；看不見或會改變排列的字元換成可見符號，免得藏住要執行的內容。
static NSString *pastePreview(NSString *text) {
    const NSUInteger maxLines=5,maxChars=80;
    text=[[text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"] stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    NSMutableArray<NSString *> *lines=[[text componentsSeparatedByString:@"\n"] mutableCopy];
    // 結尾的換行等同按下 Enter，但不會多出一行，所以標出來。
    if(lines.count>1&&!lines.lastObject.length){[lines removeLastObject];lines[lines.count-1]=[lines.lastObject stringByAppendingString:@"⏎"];}
    NSMutableArray<NSString *> *shown=[NSMutableArray array];
    for(NSString *full in lines){
        if(shown.count==maxLines)break;
        NSString *line=full;
        if(line.length>maxChars)line=[[line substringToIndex:[line rangeOfComposedCharacterSequenceAtIndex:maxChars].location] stringByAppendingString:@"…"];
        NSMutableString *visible=[NSMutableString string];
        for(NSUInteger i=0;i<line.length;i++){
            unichar c=[line characterAtIndex:i];
            if(c=='\t')[visible appendString:@"    "];
            else if(c<0x20)[visible appendFormat:@"%C",(unichar)(0x2400+c)];
            else if(c==0x7f)[visible appendString:@"␡"];
            else if((c>=0x80&&c<0xa0)||(c>=0x200b&&c<=0x200f&&c!=0x200d)||(c>=0x2028&&c<=0x202e)||(c>=0x2060&&c<=0x2069)||c==0xfeff)[visible appendFormat:@"<U+%04X>",c];
            else [visible appendFormat:@"%C",c];
        }
        [shown addObject:visible];
    }
    if(lines.count>maxLines)[shown addObject:[L(@"native.pasteMore",@"… ({n} lines in total)") stringByReplacingOccurrencesOfString:@"{n}" withString:@(lines.count).stringValue]];
    return [shown componentsJoinedByString:@"\n"];
}
static NSView *pastePreviewView(NSString *text) {
    NSTextField *label=[NSTextField labelWithString:pastePreview(text)];
    label.font=[NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];label.textColor=NSColor.secondaryLabelColor;
    label.alignment=NSTextAlignmentLeft;label.lineBreakMode=NSLineBreakByClipping;label.maximumNumberOfLines=0;
    [label sizeToFit];NSSize size=label.frame.size;label.frame=NSMakeRect(0,0,MIN(MAX(size.width,220),560),size.height);
    return label;
}
// 使用者決定後回覆引擎；mimes 與 available 的每一項都含結尾 NUL。
static void answerClipboard(HGSurface *surface,NSArray<NSData *> *mimes,NSArray<NSData *> *contents,NSArray<NSData *> *available,void *state,ghostty_clipboard_request_e request) {
    if(!surface.surface)return;
    BOOL allowed=NO;
    @try {
        NSAlert *alert=[NSAlert new];BOOL paste=request==GHOSTTY_CLIPBOARD_REQUEST_PASTE;
        if(paste){
            // 使用者自己貼上，引擎認為內容可能直接執行（有換行而程式沒開 bracketed paste，或含貼上結束碼）。
            alert.messageText=L(@"native.pasteTitle",@"Paste this text?");alert.informativeText=L(@"native.pasteBody",@"It contains line breaks or control characters, so pasting it may run commands immediately.");
            for(NSUInteger i=0;i<contents.count;i++)if(strcmp(mimes[i].bytes,"text/plain")==0){NSString *text=[[NSString alloc] initWithData:contents[i] encoding:NSUTF8StringEncoding];if(text.length)alert.accessoryView=pastePreviewView(text);break;}
        }
        else if(request==GHOSTTY_CLIPBOARD_REQUEST_KITTY_WRITE||request==GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE)alert.messageText=L(@"native.clipboardWriteTitle",@"Allow the terminal to write to the clipboard?");
        else {alert.messageText=L(@"native.clipboardReadTitle",@"Allow the terminal to access the clipboard?");alert.informativeText=L(@"native.clipboardReadBody",@"A running program is requesting the clipboard contents.");}
        [alert addButtonWithTitle:paste?L(@"native.paste",@"Paste"):L(@"native.allow",@"Allow")];[alert addButtonWithTitle:L(@"native.cancel",@"Cancel")];
        allowed=[alert runModal]==NSAlertFirstButtonReturn;
    } @catch(NSException *exception) {clipboardFailed(surface,exception);}
    if(!surface.surface)return; // 對話框開著時終端機可能已關閉，沒有 surface 就無法回覆
    if(!allowed){ghostty_surface_deny_clipboard_request(surface.surface,state);return;}
    ghostty_clipboard_content_s *items=calloc(contents.count+1,sizeof(*items));const char **types=calloc(available.count+1,sizeof(*types));
    for(NSUInteger i=0;i<contents.count;i++)items[i]=(ghostty_clipboard_content_s){.mime=mimes[i].bytes,.data=contents[i].bytes ?: "",.len=contents[i].length};
    for(NSUInteger i=0;i<available.count;i++)types[i]=available[i].bytes;
    ghostty_clipboard_complete_s complete={.contents=items,.contents_len=contents.count,.available=types,.available_len=available.count,.confirmed=true};
    ghostty_surface_complete_clipboard_request(surface.surface,&complete,state);
    free(items);free(types);
}
static void confirmClipboard(void *data,const ghostty_clipboard_confirm_s *confirm,void *state,ghostty_clipboard_request_e request) {
    HGSurface *surface=(__bridge HGSurface *)data;
    @try {
        // 內容只在這次呼叫期間有效，而且可能是二進位資料，先原樣複製。
        NSMutableArray<NSData *> *mimes=[NSMutableArray array],*contents=[NSMutableArray array],*available=[NSMutableArray array];
        for(size_t i=0;i<confirm->contents_len;i++){
            ghostty_clipboard_content_s item=confirm->contents[i];
            [mimes addObject:[NSData dataWithBytes:item.mime length:strlen(item.mime)+1]];[contents addObject:[NSData dataWithBytes:item.data length:item.len]];
        }
        for(size_t i=0;i<confirm->available_len;i++)[available addObject:[NSData dataWithBytes:confirm->available[i] length:strlen(confirm->available[i])+1]];
        // 引擎還在這個 surface 的呼叫堆疊裡；在這裡開對話框的話，期間關閉終端機會讓引擎返回後用到已釋放的 surface。
        // 不用 dispatch_async：對話框開著時 main queue 會卡住，所有終端機都不更新。只排 default mode，多個請求才會依序詢問。
        [NSRunLoop.mainRunLoop performInModes:@[NSDefaultRunLoopMode] block:^{answerClipboard(surface,mimes,contents,available,state,request);}];
    } @catch(NSException *exception) {
        clipboardFailed(surface,exception);
        if(surface.surface)ghostty_surface_deny_clipboard_request(surface.surface,state);
    }
}
// 可能在引擎持有 renderer 鎖時被呼叫（copy-on-select），不可呼叫 ghostty_surface_*。
static void writeClipboard(void *data,ghostty_clipboard_e clipboard,const ghostty_clipboard_content_s *contents,size_t count,bool confirm) {
    // macOS 沒有獨立的選取剪貼簿，寫進系統剪貼簿會讓誤選蓋掉資料，所以只處理 STANDARD。
    // copy-on-select 設為 true／clipboard 時，引擎會直接寫 STANDARD，不受這裡影響。
    if(clipboard!=GHOSTTY_CLIPBOARD_STANDARD)return;
    HGSurface *surface=(__bridge HGSurface *)data;
    @try {
        NSString *text=nil;
        for(size_t i=0;i<count;i++)if(strcmp(contents[i].mime,"text/plain")==0){text=[[NSString alloc] initWithBytes:contents[i].data length:contents[i].len encoding:NSUTF8StringEncoding];break;}
        if(!text)return;
        if(!confirm){[NSPasteboard.generalPasteboard clearContents];[NSPasteboard.generalPasteboard setString:text forType:NSPasteboardTypeString];return;}
        // 引擎返回後才開對話框，原因同 confirmClipboard。
        [NSRunLoop.mainRunLoop performInModes:@[NSDefaultRunLoopMode] block:^{
            @try {
                NSAlert *alert=[NSAlert new];alert.messageText=L(@"native.clipboardWriteTitle",@"Allow the terminal to write to the clipboard?");
                [alert addButtonWithTitle:L(@"native.allow",@"Allow")];[alert addButtonWithTitle:L(@"native.cancel",@"Cancel")];
                if([alert runModal]!=NSAlertFirstButtonReturn)return;
                [NSPasteboard.generalPasteboard clearContents];[NSPasteboard.generalPasteboard setString:text forType:NSPasteboardTypeString];
            } @catch(NSException *exception) {clipboardFailed(surface,exception);}
        }];
    } @catch(NSException *exception) {clipboardFailed(surface,exception);}
}
static void closeSurface(void *data,bool alive) {
    HGSurface *surface=(__bridge HGSurface *)data;if(!surface.closing)emit(surface.owner,@{@"type":@"close-surface",@"id":surface.identifier,@"alive":@(alive)});
}
static NSDictionary *configurationInfo(void) {
    NSMutableArray *diagnostics=[NSMutableArray array];
    for(uint32_t i=0;i<ghostty_config_diagnostics_count(config);i++)[diagnostics addObject:str(ghostty_config_get_diagnostic(config,i).message)];
    ghostty_config_color_s fg={219,219,219};getConfig("foreground",&fg);
    ghostty_config_color_s cursor={255,255,255};getConfig("cursor-color",&cursor);
    float fontSize=15;getConfig("font-size",&fontSize);
    ghostty_string_s path=ghostty_config_open_path();NSString *configPath=path.ptr?[[NSString alloc] initWithBytes:path.ptr length:path.len encoding:NSUTF8StringEncoding]:@"";ghostty_string_free(path);
    return @{@"version":@"1.4.0",@"path":configPath ?: @"",@"background":hexColor(backgroundColor()),@"foreground":[NSString stringWithFormat:@"#%02x%02x%02x",fg.r,fg.g,fg.b],@"opacity":@(numberConfig("background-opacity",1)),@"fontSize":@(fontSize),@"diagnostics":diagnostics};
}
static void reloadConfig(void) {
    ghostty_config_t fresh=ghostty_config_new();ghostty_config_load_default_files(fresh);ghostty_config_load_recursive_files(fresh);ghostty_config_finalize(fresh);
    ghostty_config_t old=config;config=fresh;
    ghostty_app_update_config(engine,config);
    for(HGSurface *surface in surfaces.allValues){ghostty_surface_update_config(surface.surface,config);[surface syncSize];}
    for(NSString *label in windows){applyWindow(windows[label]);emit(label,@{@"type":@"config",@"config":configurationInfo()});}
    if(old)ghostty_config_free(old);configureGlobalKeys();
}
static CGEventRef globalKey(CGEventTapProxy proxy,CGEventType type,CGEventRef cg,void *data) {
    if(type==kCGEventTapDisabledByTimeout||type==kCGEventTapDisabledByUserInput){if(globalTap)CGEventTapEnable(globalTap,true);return cg;}
    if(type!=kCGEventKeyDown||NSApp.active||!engine)return cg;
    NSEvent *event=[NSEvent eventWithCGEvent:cg];ghostty_input_key_s key=keyEvent(event,GHOSTTY_ACTION_PRESS);
    if(ghostty_app_key(engine,key))return NULL;return cg;
}
static void configureGlobalKeys(void) {
    if(globalSource){CFRunLoopRemoveSource(CFRunLoopGetMain(),globalSource,kCFRunLoopCommonModes);CFRelease(globalSource);globalSource=NULL;}
    if(globalTap){CFMachPortInvalidate(globalTap);CFRelease(globalTap);globalTap=NULL;}
    if(!ghostty_app_has_global_keybinds(engine))return;
    globalTap=CGEventTapCreate(kCGSessionEventTap,kCGHeadInsertEventTap,kCGEventTapOptionDefault,CGEventMaskBit(kCGEventKeyDown),globalKey,NULL);
    if(!globalTap){emit(lastWindow,@{@"type":@"warning",@"message":@"全域快捷鍵無法啟用。請在系統設定 → 隱私權與安全性 → 輔助使用，允許 HiGhostty，然後重新載入設定。"});return;}
    globalSource=CFMachPortCreateRunLoopSource(kCFAllocatorDefault,globalTap,0);CFRunLoopAddSource(CFRunLoopGetMain(),globalSource,kCFRunLoopCommonModes);CGEventTapEnable(globalTap,true);
}
static void applyWindow(NSWindow *window) {
    window.opaque=NO;window.backgroundColor=NSColor.clearColor;
    if(engine)ghostty_set_window_background_blur(engine,(__bridge void *)window);
    window.hasShadow=boolConfig("macos-window-shadow",YES);
    NSString *theme=stringConfig("window-theme");
    if([theme isEqualToString:@"dark"])window.appearance=[NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];else if([theme isEqualToString:@"light"])window.appearance=[NSAppearance appearanceNamed:NSAppearanceNameAqua];else window.appearance=nil;
    BOOL decorated=![stringConfig("window-decoration") isEqualToString:@"none"];
    NSWindowStyleMask style=window.styleMask;
    if(decorated)style|=NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable;
    else {style&=~NSWindowStyleMaskTitled;style|=NSWindowStyleMaskResizable;}
    window.styleMask=style;
    NSString *titlebar=stringConfig("macos-titlebar-style");
    window.titleVisibility=([titlebar isEqualToString:@"hidden"]||[titlebar isEqualToString:@"transparent"])?NSWindowTitleHidden:NSWindowTitleVisible;
    window.titlebarAppearsTransparent=[titlebar isEqualToString:@"transparent"]||[titlebar isEqualToString:@"hidden"];
    if([titlebar isEqualToString:@"hidden"])window.styleMask|=NSWindowStyleMaskFullSizeContentView;
    for(HGSurface *s in surfaces.allValues)if(s.window==window){s.layer.backgroundColor=[backgroundColor() colorWithAlphaComponent:transparencyEnabled?numberConfig("background-opacity",1):1].CGColor;}
}
static void toggleQuickTerminal(NSString *owner) {
    // Tauri creates the webview, then this host configures it as a macOS floating panel.
    NSWindow *window=windows[owner];
    if(![owner hasPrefix:@"quick-"]){emit(owner,@{@"type":@"quick-terminal"});return;}
    if(window.visible){[window orderOut:nil];return;}
    NSString *which=stringConfig("quick-terminal-screen");NSScreen *screen=window.screen ?: NSScreen.mainScreen;
    if([which isEqualToString:@"mouse"]){for(NSScreen *candidate in NSScreen.screens)if(NSPointInRect(NSEvent.mouseLocation,candidate.frame)){screen=candidate;break;}}
    else if([which isEqualToString:@"main"])screen=NSScreen.screens.firstObject;
    NSRect visible=screen.visibleFrame;
    NSString *position=stringConfig("quick-terminal-position");
    ghostty_config_quick_terminal_size_s size={0};getConfig("quick-terminal-size",&size);
    BOOL horizontal=![position isEqualToString:@"left"]&&![position isEqualToString:@"right"];
    double primary=horizontal?visible.size.height:visible.size.width,secondary=horizontal?visible.size.width:visible.size.height;
    primary=size.primary.tag==GHOSTTY_QUICK_TERMINAL_SIZE_PIXELS?size.primary.value.pixels:size.primary.tag==GHOSTTY_QUICK_TERMINAL_SIZE_PERCENTAGE?primary*size.primary.value.percentage:primary*0.4;
    secondary=size.secondary.tag==GHOSTTY_QUICK_TERMINAL_SIZE_PIXELS?size.secondary.value.pixels:size.secondary.tag==GHOSTTY_QUICK_TERMINAL_SIZE_PERCENTAGE?secondary*size.secondary.value.percentage:secondary;
    NSRect target=horizontal?NSMakeRect(NSMidX(visible)-secondary/2,visible.origin.y,secondary,primary):NSMakeRect(visible.origin.x,NSMidY(visible)-secondary/2,primary,secondary);
    if([position isEqualToString:@"right"])target.origin.x=NSMaxX(visible)-target.size.width;
    else if(![position isEqualToString:@"bottom"]&&horizontal)target.origin.y=NSMaxY(visible)-target.size.height;
    window.level=NSFloatingWindowLevel;window.styleMask&=~NSWindowStyleMaskTitled;
    NSString *spaces=stringConfig("quick-terminal-space-behavior");window.collectionBehavior=NSWindowCollectionBehaviorFullScreenAuxiliary|([spaces isEqualToString:@"move"]?NSWindowCollectionBehaviorMoveToActiveSpace:NSWindowCollectionBehaviorCanJoinAllSpaces);
    [window setFrame:target display:YES];[NSApp activateIgnoringOtherApps:YES];[window makeKeyAndOrderFront:nil];
    HGSurface *s=focused(owner);if(s)[window makeFirstResponder:s];
}
static void sendLatest(HGSurface *s) {
    NSDictionary *cwd=s.pendingCwd,*title=s.pendingTitle,*status=s.pendingStatus;if(!cwd&&!title&&!status)return;
    NSArray *order=s.pendingStatusOrder.array;
    s.pendingCwd=nil;s.pendingTitle=nil;s.pendingStatus=nil;s.pendingStatusOrder=nil;s.lastLatest=NSProcessInfo.processInfo.systemUptime;
    // 狀態先送：前端要先知道有回報，才不會再從標題猜狀態。
    if(status)emit(s.owner,@{@"type":@"program-status",@"id":s.identifier,@"bodies":[status objectsForKeys:order notFoundMarker:@""]});
    if(cwd)emit(s.owner,cwd);
    if(title)emit(s.owner,title);
}
static void flushLatest(NSString *identifier) {if(identifier.length)sendLatest(surfaces[identifier]);}
// 標題與目錄只有最新值有意義，程式狀態每個 id 只有最新一筆有意義：每個終端機每 50ms 最多送一次，最後一個一定會送。
// 程式全速改標題時若逐一送，WebView 消化不完，會吃掉數 GB 記憶體並讓整個 App 停止回應。
static void scheduleLatest(HGSurface *s) {
    const NSTimeInterval interval=0.05;
    // 引擎忙著處理大量訊息時 main queue 的計時器輪不到執行，所以這裡也要看時間。
    NSTimeInterval wait=s.lastLatest+interval-NSProcessInfo.processInfo.systemUptime;
    if(wait<=0){sendLatest(s);return;}
    if(s.latestScheduled)return;
    s.latestScheduled=YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(wait*NSEC_PER_SEC)),dispatch_get_main_queue(),^{s.latestScheduled=NO;if(!s.closing)sendLatest(s);});
}
static void emitLatest(HGSurface *s,NSDictionary *event) {
    if([event[@"type"] isEqual:@"title"])s.pendingTitle=event;else s.pendingCwd=event;
    scheduleLatest(s);
}
// 暫存用的 key：「種類:id」，根紀錄的 id 是空字串。clear 與 report 分開記：之後同 id 的 report 不可蓋掉 clear，
// 否則子層不會被清除。讀法同引擎的解析器：去掉前後空白、略過含不合法字元的值、重複的 key 取最後一個。
static NSString *statusKey(const char *body) {
    if(!strcmp(body,"prompt"))return @"prompt";
    char identifier[129]="";BOOL clear=NO;
    char *copy=strdup(body),*rest=copy,*field;
    while((field=strsep(&rest,":"))) {
        char key[17],value[129];int length=0;
        if(sscanf(field," %16[^ =] = %128[ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.+,/=-] %n",key,value,&length)!=2||field[length])continue;
        if(!strcmp(key,"id"))strlcpy(identifier,value,sizeof(identifier));
        else if(!strcmp(key,"state"))clear=!strcmp(value,"clear");
    }
    free(copy);
    char result[136];snprintf(result,sizeof(result),"%s:%s",clear?"clear":"report",identifier);
    return @(result);
}
static void queueStatus(HGSurface *s,const char *body) {
    NSString *key=statusKey(body);
    // 有意義的欄位都是 ASCII；未知欄位可能不是 UTF-8，不可因此丟掉整筆回報。
    NSString *text=[NSString stringWithUTF8String:body] ?: [NSString stringWithCString:body encoding:NSISOLatin1StringEncoding];
    if(!s.pendingStatus||[key isEqualToString:@"clear:"]){s.pendingStatus=[NSMutableDictionary dictionary];s.pendingStatusOrder=[NSMutableOrderedSet orderedSet];}
    [s.pendingStatusOrder removeObject:key];
    if(s.pendingStatusOrder.count>=256){[s.pendingStatus removeObjectForKey:s.pendingStatusOrder.firstObject];[s.pendingStatusOrder removeObjectAtIndex:0];}
    [s.pendingStatusOrder addObject:key];s.pendingStatus[key]=text;
    scheduleLatest(s);
}
static bool performAction(ghostty_app_t app,ghostty_target_s target,ghostty_action_s action) {
    HGSurface *surface=target.tag==GHOSTTY_TARGET_SURFACE?(__bridge HGSurface *)ghostty_surface_userdata(target.target.surface):focused(lastWindow);
    NSString *owner=surface.owner ?: lastWindow;NSString *identifier=surface.identifier ?: @"";NSWindow *window=windows[owner];
    NSDictionary *event=nil;
    switch(action.tag) {
        case GHOSTTY_ACTION_PWD: shellPid(surface);surface.cwd=str(action.action.pwd.pwd);event=@{@"type":@"cwd",@"id":identifier,@"path":surface.cwd};break;
        case GHOSTTY_ACTION_SET_TITLE: surface.title=str(action.action.set_title.title);event=@{@"type":@"title",@"id":identifier,@"title":surface.title};break;
        case GHOSTTY_ACTION_PROGRAM_STATUS:if(surface&&action.action.program_status.body)queueStatus(surface,action.action.program_status.body);return true;
        case GHOSTTY_ACTION_SET_TAB_TITLE:event=@{@"type":@"tab-title",@"id":identifier,@"title":str(action.action.set_tab_title.title)};break;
        case GHOSTTY_ACTION_NEW_WINDOW:event=@{@"type":@"new-window",@"id":identifier};break;
        case GHOSTTY_ACTION_NEW_TAB:event=@{@"type":@"new-tab",@"id":identifier};break;
        case GHOSTTY_ACTION_NEW_SPLIT:event=@{@"type":@"split",@"id":identifier,@"direction":@(action.action.new_split)};break;
        case GHOSTTY_ACTION_CLOSE_TAB:event=@{@"type":@"close-tab",@"id":identifier,@"mode":@(action.action.close_tab_mode)};break;
        case GHOSTTY_ACTION_GOTO_TAB:event=@{@"type":@"goto-tab",@"value":@(action.action.goto_tab)};break;
        case GHOSTTY_ACTION_MOVE_TAB:event=@{@"type":@"move-tab",@"value":@(action.action.move_tab.amount)};break;
        case GHOSTTY_ACTION_GOTO_SPLIT:event=@{@"type":@"goto-split",@"id":identifier,@"value":@(action.action.goto_split)};break;
        case GHOSTTY_ACTION_RESIZE_SPLIT:event=@{@"type":@"resize-split",@"id":identifier,@"direction":@(action.action.resize_split.direction),@"amount":@(action.action.resize_split.amount)};break;
        case GHOSTTY_ACTION_EQUALIZE_SPLITS:event=@{@"type":@"equalize",@"id":identifier};break;
        case GHOSTTY_ACTION_TOGGLE_SPLIT_ZOOM:event=@{@"type":@"zoom",@"id":identifier};break;
        case GHOSTTY_ACTION_GOTO_WINDOW:event=@{@"type":@"goto-window",@"value":@(action.action.goto_window)};break;
        case GHOSTTY_ACTION_CLOSE_WINDOW:event=@{@"type":@"close-window"};break;
        case GHOSTTY_ACTION_QUIT:case GHOSTTY_ACTION_CLOSE_ALL_WINDOWS:event=@{@"type":@"quit"};break;
        case GHOSTTY_ACTION_TOGGLE_TAB_OVERVIEW:event=@{@"type":@"overview"};break;
        case GHOSTTY_ACTION_TOGGLE_COMMAND_PALETTE:event=@{@"type":@"command-palette"};break;
        case GHOSTTY_ACTION_PROMPT_TITLE:event=@{@"type":@"prompt-title",@"id":identifier};break;
        case GHOSTTY_ACTION_START_SEARCH:event=@{@"type":@"search",@"id":identifier,@"needle":str(action.action.start_search.needle)};break;
        case GHOSTTY_ACTION_END_SEARCH:event=@{@"type":@"end-search"};break;
        case GHOSTTY_ACTION_SEARCH_TOTAL:event=@{@"type":@"search-total",@"value":@(action.action.search_total.total)};break;
        case GHOSTTY_ACTION_SEARCH_SELECTED:event=@{@"type":@"search-selected",@"value":@(action.action.search_selected.selected)};break;
        case GHOSTTY_ACTION_SHOW_CHILD_EXITED:event=@{@"type":@"exited",@"id":identifier,@"code":@(action.action.child_exited.exit_code)};break;
        case GHOSTTY_ACTION_OPEN_CONFIG:{ghostty_string_s path=ghostty_config_open_path();NSString *p=path.ptr?[[NSString alloc] initWithBytes:path.ptr length:path.len encoding:NSUTF8StringEncoding]:nil;if(p)[NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:p]];ghostty_string_free(path);return true;}
        case GHOSTTY_ACTION_RELOAD_CONFIG:dispatch_async(dispatch_get_main_queue(),^{reloadConfig();});return true;
        case GHOSTTY_ACTION_INITIAL_SIZE:case GHOSTTY_ACTION_RESIZE_WINDOW:return true; // 終端機跟隨視窗，不反過來依終端機大小改視窗
        case GHOSTTY_ACTION_SIZE_LIMIT:return true;
        case GHOSTTY_ACTION_CELL_SIZE:return true;
        case GHOSTTY_ACTION_TOGGLE_FULLSCREEN:[window toggleFullScreen:nil];return true;
        case GHOSTTY_ACTION_TOGGLE_MAXIMIZE:[window zoom:nil];return true;
        case GHOSTTY_ACTION_TOGGLE_WINDOW_DECORATIONS:window.styleMask^=NSWindowStyleMaskTitled;return true;
        case GHOSTTY_ACTION_TOGGLE_QUICK_TERMINAL:toggleQuickTerminal(owner);return true;
        case GHOSTTY_ACTION_TOGGLE_VISIBILITY:if(window.visible)[window orderOut:nil];else{[NSApp activateIgnoringOtherApps:YES];[window makeKeyAndOrderFront:nil];}return true;
        case GHOSTTY_ACTION_PRESENT_TERMINAL:[NSApp activateIgnoringOtherApps:YES];[window makeKeyAndOrderFront:nil];if(surface)[window makeFirstResponder:surface];return true;
        case GHOSTTY_ACTION_FLOAT_WINDOW:window.level=window.level==NSNormalWindowLevel?NSFloatingWindowLevel:NSNormalWindowLevel;return true;
        case GHOSTTY_ACTION_TOGGLE_BACKGROUND_OPACITY:transparencyEnabled=!transparencyEnabled;for(NSWindow *w in windows.allValues)applyWindow(w);return true;
        case GHOSTTY_ACTION_SECURE_INPUT:if(action.action.secure_input==GHOSTTY_SECURE_INPUT_ON)EnableSecureEventInput();else if(action.action.secure_input==GHOSTTY_SECURE_INPUT_OFF)DisableSecureEventInput();else if(IsSecureEventInputEnabled())DisableSecureEventInput();else EnableSecureEventInput();return true;
        case GHOSTTY_ACTION_CONFIG_CHANGE:return true;
        case GHOSTTY_ACTION_RENDERER_HEALTH:if(action.action.renderer_health==GHOSTTY_RENDERER_HEALTH_UNHEALTHY)emit(owner,@{@"type":@"warning",@"message":@"Ghostty Metal renderer 無法正常繪製"});return true;
        case GHOSTTY_ACTION_QUIT_TIMER:return true;
        case GHOSTTY_ACTION_COLOR_CHANGE:emit(owner,@{@"type":@"color",@"kind":@(action.action.color_change.kind),@"color":[NSString stringWithFormat:@"#%02x%02x%02x",action.action.color_change.r,action.action.color_change.g,action.action.color_change.b]});return true;
        case GHOSTTY_ACTION_MOUSE_SHAPE:if(action.action.mouse_shape==GHOSTTY_MOUSE_SHAPE_TEXT)[NSCursor.IBeamCursor set];else if(action.action.mouse_shape==GHOSTTY_MOUSE_SHAPE_POINTER)[NSCursor.pointingHandCursor set];else [NSCursor.arrowCursor set];return true;
        case GHOSTTY_ACTION_MOUSE_VISIBILITY:[NSCursor setHiddenUntilMouseMoves:action.action.mouse_visibility==GHOSTTY_MOUSE_HIDDEN];return true;
        case GHOSTTY_ACTION_MOUSE_OVER_LINK:surface.hoverLink=action.action.mouse_over_link.len?[[NSString alloc] initWithBytes:action.action.mouse_over_link.url length:action.action.mouse_over_link.len encoding:NSUTF8StringEncoding]:nil;return true;
        case GHOSTTY_ACTION_RENDER:if(surface.surface)ghostty_surface_draw(surface.surface);return true;
        case GHOSTTY_ACTION_SCROLLBAR:return true;
        case GHOSTTY_ACTION_RING_BELL:{
            NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
            if(surface){if(now-surface.lastBell<0.2)return true;surface.lastBell=now;} // 連續響鈴只需要一聲與一個提示
            NSBeep();emit(owner,@{@"type":@"bell",@"id":identifier});return true;
        }
        case GHOSTTY_ACTION_OPEN_URL:{
            NSString *url=[[NSString alloc] initWithBytes:action.action.open_url.url length:action.action.open_url.len encoding:NSUTF8StringEncoding];
            // ⌘點擊：檔案開 HiGhostty 預覽、資料夾在 Finder 顯示，其餘（網址）照舊交給系統。
            BOOL isDir=NO;NSString *path=HGResolveTerminalPath(url,surface.cwd,&isDir);
            if(path&&!isDir){emit(owner,@{@"type":@"open-path",@"id":identifier,@"path":path});return true;}
            if(path){[NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:path]]];return true;}
            NSURL *u=url?[NSURL URLWithString:url]:nil;if(u)[NSWorkspace.sharedWorkspace openURL:u];return true;}
        case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:{
            UNMutableNotificationContent *content=[UNMutableNotificationContent new];content.title=str(action.action.desktop_notification.title);content.body=str(action.action.desktop_notification.body);
            emit(owner,@{@"type":@"notify",@"id":identifier,@"title":content.title,@"body":content.body});
            // Debug builds run the bare executable, not an .app. UserNotifications then throws
            // NSInternalInconsistencyException from currentNotificationCenter and aborts the process.
            if(![NSBundle.mainBundle.bundlePath.pathExtension isEqualToString:@"app"])return true;
            @try {
                [UNUserNotificationCenter.currentNotificationCenter requestAuthorizationWithOptions:UNAuthorizationOptionAlert completionHandler:^(BOOL allowed,NSError *error){
                    if(!allowed)return;
                    @try { [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:[UNNotificationRequest requestWithIdentifier:NSUUID.UUID.UUIDString content:content trigger:nil] withCompletionHandler:nil]; }
                    @catch(NSException *exception) { NSLog(@"[HiGhostty] desktop notification failed: %@ %@", exception.name, exception.reason); }
                }];
            } @catch(NSException *exception) { NSLog(@"[HiGhostty] desktop notification failed: %@ %@", exception.name, exception.reason); }
            return true;
        }
        case GHOSTTY_ACTION_PROGRESS_REPORT:case GHOSTTY_ACTION_COMMAND_FINISHED:case GHOSTTY_ACTION_KEY_SEQUENCE:case GHOSTTY_ACTION_KEY_TABLE:case GHOSTTY_ACTION_READONLY:return true;
        case GHOSTTY_ACTION_SELECTION_CHANGED:return true; // 引擎此時持有 renderer 鎖，不可呼叫會取鎖的 ghostty_surface_*
        case GHOSTTY_ACTION_SET_WINDOW_TITLE:case GHOSTTY_ACTION_EXPORT_TERMINAL_IO:case GHOSTTY_ACTION_MOVE_TAB_TO_NEW_WINDOW:return false; // 不支援，也不跳警告
        case GHOSTTY_ACTION_UNDO:event=@{@"type":@"undo"};break;
        case GHOSTTY_ACTION_REDO:event=@{@"type":@"redo"};break;
        default:emit(owner,@{@"type":@"warning",@"message":[NSString stringWithFormat:@"此原生宿主尚未實作 Ghostty action %d",action.tag]});return false;
    }
    if(event&&surface&&(action.tag==GHOSTTY_ACTION_SET_TITLE||action.tag==GHOSTTY_ACTION_PWD))emitLatest(surface,event);
    else if(event)emit(owner,event);
    return true;
}
// 一次 tick 可能連續處理大量動作才返回，每個動作各自釋放暫存物件。
static bool nativeAction(ghostty_app_t app,ghostty_target_s target,ghostty_action_s action) {
    @autoreleasepool {return performAction(app,target,action);}
}

static NSDictionary *initialize(NSWindow *window,NSString *label,NSString *resources) {
    windows[label]=window;lastWindow=label;
    NSView *web=nil;for(NSView *v in window.contentView.subviews)if([v isKindOfClass:NSClassFromString(@"WKWebView")])web=v;
    if(web){[web setValue:@NO forKey:@"drawsBackground"];}
    if(!engine){
        resourcePath=resources;setenv("GHOSTTY_RESOURCES_DIR",resources.UTF8String,1);
        NSString *terminfo=[[resources stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"terminfo"];
        setenv("TERMINFO",terminfo.UTF8String,1);
        // macOS GUI processes often inherit the C locale, which breaks shell Unicode.
        const char *locale=getenv("LC_ALL") ?: getenv("LC_CTYPE") ?: getenv("LANG");
        if(!locale||strcmp(locale,"C")==0||strcmp(locale,"POSIX")==0){setenv("LANG","en_US.UTF-8",1);setenv("LC_CTYPE","UTF-8",1);if(getenv("LC_ALL"))setenv("LC_ALL","en_US.UTF-8",1);}
        if(ghostty_init(0,NULL)!=GHOSTTY_SUCCESS)return @{@"error":@"Ghostty 初始化失敗"};
        config=ghostty_config_new();ghostty_config_load_default_files(config);ghostty_config_load_recursive_files(config);ghostty_config_finalize(config);
        ghostty_runtime_config_s runtime={.supports_selection_clipboard=true,.wakeup_cb=wakeup,.action_cb=nativeAction,.read_clipboard_cb=readClipboard,.confirm_read_clipboard_cb=confirmClipboard,.write_clipboard_cb=writeClipboard,.close_surface_cb=closeSurface};
        engine=ghostty_app_new(&runtime,config);if(!engine)return @{@"error":@"無法建立 Ghostty app"};
        configureGlobalKeys();
        localMonitor=[NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event){
            @try {
                if(!engine)return event;
                NSString *pressed=event.charactersIgnoringModifiers.lowercaseString;
                NSEventModifierFlags flags=event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
                NSEventModifierFlags command=NSEventModifierFlagCommand, shift=NSEventModifierFlagShift;
                NSEventModifierFlags relevant=flags&(command|shift|NSEventModifierFlagOption|NSEventModifierFlagControl);
                if(relevant==(command|shift)&&[pressed isEqualToString:@"b"]){emit(lastWindow,@{@"type":@"toggle-sidebar"});return nil;}
                if(relevant==(command|shift)&&[pressed isEqualToString:@"t"]){emit(lastWindow,@{@"type":@"duplicate-tab"});return nil;}
                if(relevant==(command|shift)&&[pressed isEqualToString:@"p"]){emit(lastWindow,@{@"type":@"toggle-palette"});return nil;}
                if(relevant==(command|shift)&&[pressed isEqualToString:@"l"]){emit(lastWindow,@{@"type":@"toggle-todo"});return nil;}
                if(relevant==command&&pressed.length==1){
                    // ⌘0 toggles the files panel like ⌘O; ⌘1～⌘9 switch tabs.
                    if([pressed isEqualToString:@"0"]){emit(lastWindow,@{@"type":@"browse"});return nil;}
                    NSInteger value=[pressed integerValue];
                    if(value>=1&&value<=9){emit(lastWindow,@{@"type":@"goto-tab",@"value":@(value)});return nil;}
                }
                ghostty_input_key_s key=keyEvent(event,GHOSTTY_ACTION_PRESS);
                if(ghostty_app_key(engine,key))return nil;
                if([pressed isEqualToString:@"o"]&&(relevant&command)){
                    HGSurface *s=focused(lastWindow);if(!s||!ghostty_surface_key_is_binding(s.surface,key,NULL)){emit(lastWindow,@{@"type":@"browse"});return nil;}
                }
                return event;
            } @catch(NSException *exception) {
                emit(lastWindow,@{@"type":@"warning",@"message":[NSString stringWithFormat:@"快捷鍵處理失敗：%@ %@",exception.name,exception.reason ?: @""]});
                return event;
            }
        }];
        observers=[NSMutableArray array];NSNotificationCenter *nc=NSNotificationCenter.defaultCenter;
        for(NSString *name in @[NSApplicationDidBecomeActiveNotification,NSApplicationDidResignActiveNotification]) [observers addObject:[nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n){ghostty_app_set_focus(engine,NSApp.active);}]];
        [observers addObject:[nc addObserverForName:NSWindowDidResignKeyNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n){NSWindow *w=n.object;NSString *owner=[windows allKeysForObject:w].firstObject;if([owner hasPrefix:@"quick-"]&&boolConfig("quick-terminal-autohide",YES))[w orderOut:nil];}]];
        [observers addObject:[nc addObserverForName:NSWindowDidBecomeKeyNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n){NSString *owner=[windows allKeysForObject:n.object].firstObject;if(owner)lastWindow=owner;}]];
        themeObserver=[NSDistributedNotificationCenter.defaultCenter addObserverForName:@"AppleInterfaceThemeChangedNotification" object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n){BOOL dark=[[NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua,NSAppearanceNameDarkAqua]] isEqualToString:NSAppearanceNameDarkAqua];ghostty_app_set_color_scheme(engine,dark?GHOSTTY_COLOR_SCHEME_DARK:GHOSTTY_COLOR_SCHEME_LIGHT);}];
    }
    applyWindow(window);
    BOOL dark=[[window.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua,NSAppearanceNameDarkAqua]] isEqualToString:NSAppearanceNameDarkAqua];
    ghostty_app_set_color_scheme(engine,dark?GHOSTTY_COLOR_SCHEME_DARK:GHOSTTY_COLOR_SCHEME_LIGHT);
    if([label hasPrefix:@"quick-"])toggleQuickTerminal(label);
    return configurationInfo();
}

static NSDictionary *processInfo(HGSurface *surface) {
    // shellPid can resolve the foreground shell before its identity is cached
    // (for example while `login` is still handing off to zsh). Always exclude
    // the resolved shell PID itself from the work list as well as the cached
    // PID/start-time pair below.
    int32_t primaryShellPid=shellPid(surface);
    int32_t pid=highostty_surface_pid(surface.surface);
    if(ghostty_surface_process_exited(surface.surface)&&surface.rootPid==0)pid=0;
    struct proc_bsdinfo root={0};
    if(pid>0&&proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&root,sizeof(root))==sizeof(root)){
        uint64_t started=root.pbi_start_tvsec*1000000ULL+root.pbi_start_tvusec;
        if(surface.rootPid==0){surface.rootPid=pid;surface.rootStart=started;}
        if(surface.rootStart!=started)return @{@"cwd":surface.cwd ?: @"",@"running":@[],@"pids":@[],@"exited":@YES};
    }
    NSMutableArray *pids=[NSMutableArray array],*names=[NSMutableArray array];
    if(pid>0){
        int size=proc_listallpids(NULL,0);pid_t *all=calloc(size+64,sizeof(pid_t));int count=proc_listallpids(all,(size+64)*sizeof(pid_t));
        NSMutableSet *family=[NSMutableSet setWithObject:@(pid)];NSMutableArray *records=[NSMutableArray array];
        for(int i=0;i<count;i++){struct proc_bsdinfo info={0};if(all[i]>0&&proc_pidinfo(all[i],PROC_PIDTBSDINFO,0,&info,sizeof(info))==sizeof(info)){[records addObject:@{@"pid":@(all[i]),@"ppid":@(info.pbi_ppid),@"sid":@(getsid(all[i])),@"status":@(info.pbi_status),@"start":@(info.pbi_start_tvsec*1000000ULL+info.pbi_start_tvusec),@"name":processName(info)}];}}
        free(all);BOOL added;do{added=NO;for(NSDictionary *r in records){if(![family containsObject:r[@"pid"]]&&([family containsObject:r[@"ppid"]]||[r[@"sid"] intValue]==pid)){[family addObject:r[@"pid"]];added=YES;}}}while(added);
        // libghostty may expose the login wrapper as its process PID, while
        // macOS reparents the interactive shell during login handoff. Resolve
        // the closest shell in this surface's process tree so an idle prompt
        // is never reported as a background job.
        NSSet *shellNames=[NSSet setWithArray:@[@"zsh",@"bash",@"fish",@"sh",@"nu",@"elvish",@"tcsh",@"csh"]];
        int32_t treeShellPid=0;NSUInteger bestDepth=NSUIntegerMax;
        for(NSDictionary *candidate in records){
            if(![family containsObject:candidate[@"pid"]]||![shellNames containsObject:candidate[@"name"]])continue;
            int32_t parent=[candidate[@"ppid"] intValue];NSUInteger depth=0;
            while(parent!=pid&&depth<64){NSDictionary *parentRecord=nil;for(NSDictionary *record in records)if([record[@"pid"] intValue]==parent){parentRecord=record;break;}if(!parentRecord)break;parent=[parentRecord[@"ppid"] intValue];depth++;}
            if(parent==pid&&depth<bestDepth){bestDepth=depth;treeShellPid=[candidate[@"pid"] intValue];}
        }
        for(NSDictionary *r in records)if([family containsObject:r[@"pid"]]&&[r[@"pid"] intValue]!=pid&&[r[@"status"] intValue]!=SZOMB){
            [pids addObject:r];
            BOOL primary=[r[@"pid"] intValue]==primaryShellPid||[r[@"pid"] intValue]==treeShellPid||([r[@"pid"] intValue]==surface.primaryPid&&[r[@"start"] unsignedLongLongValue]==surface.primaryStart);
            if(!primary&&!idleProcess([r[@"pid"] intValue],r[@"name"]))[names addObject:[NSString stringWithFormat:@"%@ (%@)",r[@"name"],r[@"pid"]]];
        }
        // cwd fallback when shell integration is disabled. This is a direct syscall.
        struct proc_vnodepathinfo cwd={0};if(proc_pidinfo(shellPid(surface),PROC_PIDVNODEPATHINFO,0,&cwd,sizeof(cwd))==sizeof(cwd)){NSString *path=str(cwd.pvi_cdir.vip_path);if(path.length&&![path isEqualToString:surface.cwd]){surface.cwd=path;emit(surface.owner,@{@"type":@"cwd",@"id":surface.identifier,@"path":path});}}
    }
    BOOL exited=ghostty_surface_process_exited(surface.surface);
    return @{@"cwd":surface.cwd ?: @"",@"running":names,@"pids":pids,@"exited":@(exited),@"needsConfirm":@(ghostty_surface_needs_confirm_quit(surface.surface))};
}
// A process as the base names of its argv[0] and first non-option argument: `node /x/bin/codex` gives
// ["node","codex"]. Empty when it cannot be read.
static NSArray<NSString *> *programWords(int pid) {
    int mib[3]={CTL_KERN,KERN_PROCARGS2,pid};size_t size=0;
    if(sysctl(mib,3,NULL,&size,NULL,0)!=0||size<=sizeof(int))return @[];
    char *buffer=calloc(1,size+1);if(!buffer)return @[];
    NSMutableArray *words=[NSMutableArray array];
    if(sysctl(mib,3,buffer,&size,NULL,0)==0&&size>sizeof(int)){
        int argc=0;memcpy(&argc,buffer,sizeof(argc));
        // Layout: argc, executable path, NUL padding, then the arguments.
        char *p=buffer+sizeof(int),*end=buffer+size;
        p+=strnlen(p,end-p);while(p<end&&!*p)p++;
        for(int index=0;index<argc&&p<end&&words.count<2;index++){
            size_t length=strnlen(p,end-p);
            if(index==0||p[0]!='-'){NSString *word=[[NSString alloc] initWithBytes:p length:length encoding:NSUTF8StringEncoding];[words addObject:word.lastPathComponent ?: @""];}
            p+=length+1;
        }
    }
    free(buffer);return words;
}
// The programs in the foreground process group of a process's terminal (what the user sees), leader first.
// The leader alone is not enough: a command run without an interactive shell shares the group of its
// `login` or script wrapper. kinfo_proc is readable for the root-owned `login` too, unlike proc_pidinfo.
static NSArray<NSArray<NSString *> *> *foregroundProgram(int pid) {
    struct kinfo_proc info={0};size_t size=sizeof(info);int query[4]={CTL_KERN,KERN_PROC,KERN_PROC_PID,pid};
    if(pid<=0||sysctl(query,4,&info,&size,NULL,0)!=0||!size||info.kp_eproc.e_tpgid<=0)return @[];
    int leader=info.kp_eproc.e_tpgid;pid_t members[32]={0};
    int bytes=proc_listpids(PROC_PGRP_ONLY,(uint32_t)leader,members,sizeof(members));
    NSMutableArray<NSNumber *> *pids=[NSMutableArray array];
    for(int index=0;index<bytes/(int)sizeof(pid_t);index++)if(members[index]>0&&members[index]!=leader)[pids addObject:@(members[index])];
    [pids sortUsingSelector:@selector(compare:)];[pids insertObject:@(leader) atIndex:0];
    NSMutableArray *out=[NSMutableArray array];
    for(NSNumber *member in pids){NSArray *words=programWords(member.intValue);if(words.count)[out addObject:words];}
    return out;
}
// `panes` maps a tmux surface to its pane's shell pid; the surface itself only runs the tmux client.
static NSDictionary *foregroundPrograms(NSArray *ids,NSDictionary *panes) {
    NSMutableDictionary *out=[NSMutableDictionary dictionary];
    for(NSString *identifier in ids){
        HGSurface *s=surfaces[identifier];if(!s||!s.surface||s.closing||ghostty_surface_process_exited(s.surface))continue;
        int pid=panes[identifier]?[panes[identifier] intValue]:highostty_surface_pid(s.surface);
        out[identifier]=foregroundProgram(pid);
    }
    return @{@"programs":out};
}
// Visible screen text plus the agent-looking process name of each requested
// surface, for attention detection. The process walk is cached for a few seconds.
static NSDictionary *scanSurfaces(NSArray *ids,NSArray *agents) {
    static NSMutableDictionary<NSString *,NSDictionary *> *agentCache;
    if(!agentCache)agentCache=[NSMutableDictionary dictionary];
    // Agent process names come from the prompt rules (regex fragments); fall back to the built-in list.
    NSRegularExpression *agentName=nil;
    if([agents isKindOfClass:NSArray.class]&&agents.count)agentName=[NSRegularExpression regularExpressionWithPattern:[NSString stringWithFormat:@"^(%@)\\b",[agents componentsJoinedByString:@"|"]] options:NSRegularExpressionCaseInsensitive error:nil];
    if(!agentName)agentName=[NSRegularExpression regularExpressionWithPattern:@"^(claude|codex|agy|grok|copilot|aider|opencode|\\d+\\.\\d+\\.\\d+|node|python3?|bun|deno)\\b" options:0 error:nil];
    NSMutableDictionary *out=[NSMutableDictionary dictionary];
    for(NSString *identifier in ids){
        HGSurface *s=surfaces[identifier];if(!s||!s.surface||s.closing)continue;
        NSString *text=@"";
        ghostty_selection_s selection={.top_left={.tag=GHOSTTY_POINT_VIEWPORT,.coord=GHOSTTY_POINT_COORD_TOP_LEFT},.bottom_right={.tag=GHOSTTY_POINT_VIEWPORT,.coord=GHOSTTY_POINT_COORD_BOTTOM_RIGHT}};
        ghostty_text_s raw={0};
        if(ghostty_surface_read_text(s.surface,selection,&raw)){text=[[NSString alloc] initWithBytes:raw.text length:raw.text_len encoding:NSUTF8StringEncoding] ?: @"";ghostty_surface_free_text(s.surface,&raw);}
        NSDictionary *cached=agentCache[identifier];NSTimeInterval now=NSDate.timeIntervalSinceReferenceDate;
        if(!cached||now-[cached[@"t"] doubleValue]>5){
            NSString *agent=@"";
            for(NSString *name in processInfo(s)[@"running"]){if([agentName firstMatchInString:name options:0 range:NSMakeRange(0,name.length)]){agent=[name componentsSeparatedByString:@" ("].firstObject;break;}}
            cached=@{@"t":@(now),@"agent":agent};agentCache[identifier]=cached;
        }
        out[identifier]=@{@"text":text,@"agent":cached[@"agent"]};
    }
    return @{@"screens":out};
}
// 終端機文字（agent 控制指令的 surface read／wait）：目前畫面，或含捲動緩衝的全部。過長時只留尾端，避免一次傳數 MB。
static NSDictionary *readSurface(HGSurface *s,BOOL scrollback) {
    if(!s||!s.surface||s.closing)return @{@"error":@"找不到終端機"};
    ghostty_point_tag_e tag=scrollback?GHOSTTY_POINT_SCREEN:GHOSTTY_POINT_VIEWPORT;
    ghostty_selection_s selection={.top_left={.tag=tag,.coord=GHOSTTY_POINT_COORD_TOP_LEFT},.bottom_right={.tag=tag,.coord=GHOSTTY_POINT_COORD_BOTTOM_RIGHT}};
    ghostty_text_s raw={0};NSString *text=@"";
    if(ghostty_surface_read_text(s.surface,selection,&raw)){text=[[NSString alloc] initWithBytes:raw.text length:raw.text_len encoding:NSUTF8StringEncoding] ?: @"";ghostty_surface_free_text(s.surface,&raw);}
    const NSUInteger limit=1<<21;
    if(text.length>limit){NSUInteger start=[text rangeOfComposedCharacterSequenceAtIndex:text.length-limit].location;text=[text substringFromIndex:start];}
    return @{@"text":text};
}
// agent 控制指令的 key op：以邏輯鍵名直接組出 Ghostty 按鍵事件（按下＋放開），不經 NSEvent／輸入法路徑，
// 所以與 HGSurface 的輸入方法（docs/keyboard-input.md）互不影響。keycode 為 macOS 虛擬鍵碼。
static NSDictionary *sendNamedKey(HGSurface *s,NSString *name) {
    if(!s||!s.surface||s.closing)return @{@"error":@"找不到終端機"};
    static NSDictionary<NSString *,NSArray<NSNumber *> *> *table;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        NSMutableDictionary *t=[@{@"enter":@[@36,@13],@"tab":@[@48,@9],@"esc":@[@53,@27],@"backspace":@[@51,@127],@"up":@[@126,@0xF700],@"down":@[@125,@0xF701],@"left":@[@123,@0xF702],@"right":@[@124,@0xF703]} mutableCopy];
        NSDictionary<NSString *,NSNumber *> *ansi=@{@"a":@0,@"b":@11,@"c":@8,@"d":@2,@"e":@14,@"f":@3,@"g":@5,@"h":@4,@"i":@34,@"j":@38,@"k":@40,@"l":@37,@"m":@46,@"n":@45,@"o":@31,@"p":@35,@"q":@12,@"r":@15,@"s":@1,@"t":@17,@"u":@32,@"v":@9,@"w":@13,@"x":@7,@"y":@16,@"z":@6};
        for(NSString *letter in ansi)t[[@"ctrl+" stringByAppendingString:letter]]=@[ansi[letter],@([letter characterAtIndex:0])];
        table=t;
    });
    NSArray<NSNumber *> *entry=table[name];
    if(!entry)return @{@"error":[NSString stringWithFormat:@"不支援的按鍵：%@",name]};
    ghostty_input_key_s key={.action=GHOSTTY_ACTION_PRESS,.mods=[name hasPrefix:@"ctrl+"]?GHOSTTY_MODS_CTRL:GHOSTTY_MODS_NONE,.consumed_mods=GHOSTTY_MODS_NONE,.keycode=entry[0].unsignedIntValue,.text=NULL,.unshifted_codepoint=entry[1].unsignedIntValue,.composing=false};
    ghostty_surface_key(s.surface,key);
    key.action=GHOSTTY_ACTION_RELEASE;
    ghostty_surface_key(s.surface,key);
    return @{};
}
static NSDictionary *destroySurface(HGSurface *surface,BOOL force) {
    NSDictionary *info=processInfo(surface);NSArray *running=info[@"running"];
    // tmux 窗格的前景行程只是 tmux client；終止它不會結束 session（session 由前端另外決定是否 kill）。
    if(!force&&!surface.tmux&&(running.count||[info[@"needsConfirm"] boolValue]))return @{@"error":@"仍有工作執行，請確認終止",@"running":running};
    NSArray *pids=info[@"pids"];
    for(NSDictionary *r in [pids reverseObjectEnumerator]){struct proc_bsdinfo current={0};int pid=[r[@"pid"] intValue];if(proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&current,sizeof(current))==sizeof(current)&&current.pbi_start_tvsec*1000000ULL+current.pbi_start_tvusec==[r[@"start"] unsignedLongLongValue]){if(kill(pid,SIGKILL)<0&&errno!=ESRCH)return @{@"error":str(strerror(errno))};}}
    // Do not release a surface while descendants are still running. Retry is safe.
    for(int attempt=0;attempt<50;attempt++){BOOL alive=NO;for(NSDictionary *r in pids){struct proc_bsdinfo current={0};int pid=[r[@"pid"] intValue];if(proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&current,sizeof(current))==sizeof(current)&&current.pbi_status!=SZOMB&&current.pbi_start_tvsec*1000000ULL+current.pbi_start_tvusec==[r[@"start"] unsignedLongLongValue])alive=YES;}if(!alive)break;if(attempt==49)return @{@"error":@"程序尚未結束，請重試關閉"};usleep(10000);}
    surface.closing=YES;
    ghostty_surface_t native=surface.surface;surface.surface=NULL;
    ghostty_surface_free(native); // engine joins the IO thread and reaps its child
    [surface removeFromSuperview];[surfaces removeObjectForKey:surface.identifier];emit(surface.owner,@{@"type":@"removed",@"id":surface.identifier});
    return @{@"closed":@YES};
}
static NSView *findWebView(NSView *view) {if([view isKindOfClass:NSClassFromString(@"WKWebView")])return view;for(NSView *child in view.subviews){NSView *found=findWebView(child);if(found)return found;}return nil;}
// The web overlay (command palette) must appear above native terminals, so the
// overlapping part of each terminal is masked out instead of resizing it.
// cutoutRequests[window label][slot] = overlay-cutout request. Slots let several overlays
// (palette / attention / usage share "default"; the files drop-down uses "files") be open together.
// "float" is the floating tab's frame. Only `layout` sets it, already converted to native web points, and it
// is cut out of the main terminals only.
static NSMutableDictionary<NSString *,NSMutableDictionary *> *cutoutRequests;
// rect minus hole, as up to four disjoint pieces.
static void subtractRect(NSRect rect,NSRect hole,NSMutableArray<NSValue *> *out) {
    NSRect cut=NSIntersectionRect(rect,hole);
    if(NSIsEmptyRect(cut)){[out addObject:[NSValue valueWithRect:rect]];return;}
    if(cut.origin.y>rect.origin.y)[out addObject:[NSValue valueWithRect:NSMakeRect(rect.origin.x,rect.origin.y,rect.size.width,cut.origin.y-rect.origin.y)]];
    if(NSMaxY(cut)<NSMaxY(rect))[out addObject:[NSValue valueWithRect:NSMakeRect(rect.origin.x,NSMaxY(cut),rect.size.width,NSMaxY(rect)-NSMaxY(cut))]];
    if(cut.origin.x>rect.origin.x)[out addObject:[NSValue valueWithRect:NSMakeRect(rect.origin.x,cut.origin.y,cut.origin.x-rect.origin.x,cut.size.height)]];
    if(NSMaxX(cut)<NSMaxX(rect))[out addObject:[NSValue valueWithRect:NSMakeRect(NSMaxX(cut),cut.origin.y,NSMaxX(rect)-NSMaxX(cut),cut.size.height)]];
}
static void setCutout(NSString *label,NSString *slot,NSDictionary *request) {
    if(!cutoutRequests)cutoutRequests=[NSMutableDictionary dictionary];
    NSMutableDictionary *slots=cutoutRequests[label];if(!slots)cutoutRequests[label]=slots=[NSMutableDictionary dictionary];
    if([request[@"width"] doubleValue]>0&&[request[@"height"] doubleValue]>0)slots[slot]=request;else [slots removeObjectForKey:slot];
}
static void applyCutout(HGSurface *s,NSView *web) {
    // Disjoint holes, so the even-odd mask doesn't un-cut where two overlays overlap.
    NSMutableArray<NSValue *> *holes=[NSMutableArray array];
    if(web&&!s.hidden){
        NSDictionary<NSString *,NSDictionary *> *slots=cutoutRequests[s.owner];
        for(NSString *slot in slots){
            BOOL floatSlot=[slot isEqualToString:@"float"];
            if(floatSlot&&s.floating)continue;
            NSDictionary *cutoutRequest=slots[slot];
            // 視窗縮放途中浮動終端機停在 layoutRect 不動，所以它的洞也不能隨網頁寬度重新換算。
            double ratio=floatSlot?1:web.bounds.size.width/[cutoutRequest[@"viewportWidth"] doubleValue];
            if(!isfinite(ratio)||ratio<=0)continue;
            NSRect rect=NSMakeRect([cutoutRequest[@"x"] doubleValue]*ratio,[cutoutRequest[@"y"] doubleValue]*ratio,[cutoutRequest[@"width"] doubleValue]*ratio,[cutoutRequest[@"height"] doubleValue]*ratio);
            if(!web.isFlipped)rect.origin.y=web.bounds.size.height-rect.origin.y-rect.size.height;
            rect=[web convertRect:rect toView:s.superview];
            rect=NSIntersectionRect([s convertRect:rect fromView:s.superview],s.bounds);
            if(NSIsEmptyRect(rect))continue;
            NSMutableArray<NSValue *> *pieces=[NSMutableArray arrayWithObject:[NSValue valueWithRect:rect]];
            for(NSValue *old in holes){NSMutableArray<NSValue *> *next=[NSMutableArray array];for(NSValue *piece in pieces)subtractRect(piece.rectValue,old.rectValue,next);pieces=next;}
            [holes addObjectsFromArray:pieces];
        }
    }
    s.cutouts=holes;
    s.wantsLayer=YES;
    if(!holes.count){s.layer.mask=nil;return;}
    CGMutablePathRef path=CGPathCreateMutable();
    CGPathAddRect(path,NULL,NSRectToCGRect(s.bounds));
    for(NSValue *hole in holes)CGPathAddRect(path,NULL,NSRectToCGRect(hole.rectValue));
    CAShapeLayer *mask=[CAShapeLayer layer];mask.frame=s.bounds;mask.path=path;mask.fillRule=kCAFillRuleEvenOdd;
    CGPathRelease(path);
    s.layer.mask=mask;
}
static void setOccluded(HGSurface *s,BOOL occluded) {
    s.occluded=occluded;ghostty_surface_set_occlusion(s.surface,!occluded);
}
// 網頁座標（左上為原點）的矩形 → 原生 view 的 frame，並同步 Ghostty 大小與遮罩。
static void placeSurface(HGSurface *s,NSView *web,NSRect rect) {
    if(!web.isFlipped)rect.origin.y=web.bounds.size.height-rect.origin.y-rect.size.height;
    if(web)rect=[web convertRect:rect toView:s.superview];
    // libghostty 會丟棄大小與「layer 邊界×scale（取整）」不符的畫面；帶小數的 frame 會讓每一幀都被丟掉，
    // 畫面停在舊內容（殘影）。對齊到裝置像素，兩邊算出的像素數才會一致。
    rect=[s.superview backingAlignedRect:rect options:NSAlignAllEdgesNearest];
    s.frame=rect;s.hidden=s.suspended||rect.size.width<1||rect.size.height<1;
    if(s.surface){
        // 隱藏時引擎已清空畫面緩衝，layer 卻還指著它；大小沒變就不會自動重繪，會先閃一次空白。只在重新顯示時要求同步重繪。
        BOOL reappearing=s.occluded&&!s.hidden;
        setOccluded(s,s.hidden);if(!s.hidden)[s syncSize];
        // 主執行緒卡住時，隱藏前排隊的舊畫面會在同步重繪之後才設進 layer（已被清空），所以排在它後面再請引擎重畫一次。
        if(reappearing){[s.layer setNeedsDisplay];dispatch_async(dispatch_get_main_queue(),^{if(s.surface)ghostty_surface_refresh(s.surface);});}
    }
    applyCutout(s,web);
}
// 視窗縮放（含雙擊標題列的動畫）途中，網頁要等動畫結束才會送來新的 layout；
// 這裡先依網頁大小的變化比例調整終端機，之後 layout 再校正成精確值。
static void followWindowResize(NSWindow *window,NSString *label) {
    NSView *web=findWebView(window.contentView);
    if(!web)return;
    for(HGSurface *s in surfaces.allValues){
        if(![s.owner isEqualToString:label]||s.hidden||s.layoutWebSize.width<1||s.layoutWebSize.height<1)continue;
        // 浮動頁籤不縮放，只重新對齊網頁左上角（與它的 `float` 洞一致），等 layout 校正。
        if(s.floating){placeSurface(s,web,s.layoutRect);continue;}
        // 側邊欄、標題列這些固定尺寸不隨視窗縮放：終端機區域的左／上邊界固定、右／下邊距固定，
        // 多出來的寬高全給區域；區域內的分割窗格才按比例分配。
        NSRect a=s.layoutArea,r=s.layoutRect;
        if(a.size.width<1||a.size.height<1)continue;
        // 只跟隨縮小：縮放動畫期間網頁內容不會更新，放大時終端機若先長大就會超出畫面上看得到的介面。
        double sx=MAX(1,a.size.width+MIN(0,web.bounds.size.width-s.layoutWebSize.width))/a.size.width;
        double sy=MAX(1,a.size.height+MIN(0,web.bounds.size.height-s.layoutWebSize.height))/a.size.height;
        placeSurface(s,web,NSMakeRect(a.origin.x+(r.origin.x-a.origin.x)*sx,a.origin.y+(r.origin.y-a.origin.y)*sy,r.size.width*sx,r.size.height*sy));
    }
}
static NSMutableDictionary<NSString *,NSNumber *> *lastResizeAt; // label → 最近一次視窗縮放的時間
static void observeWindowResize(NSWindow *window,NSString *label) {
    static NSMutableSet<NSString *> *observed;
    if(!observed)observed=[NSMutableSet set];
    if(!lastResizeAt)lastResizeAt=[NSMutableDictionary dictionary];
    if([observed containsObject:label])return;
    [observed addObject:label];
    __weak NSWindow *weak=window;
    [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidResizeNotification object:window queue:nil usingBlock:^(NSNotification *note){
        // AppKit 回呼不可讓 exception 漏出。
        @try{NSWindow *w=weak;if(w){lastResizeAt[label]=@(CACurrentMediaTime());followWindowResize(w,label);}}@catch(NSException *e){}
    }];
}
char *hg_command(void *windowPointer,const char *labelString,const char *resources,const char *request,hg_event_cb callback) {
    NSCAssert(NSThread.isMainThread,@"Native Ghostty must run on the AppKit thread");
    @autoreleasepool {
        if(!surfaces)surfaces=[NSMutableDictionary dictionary];if(!windows)windows=[NSMutableDictionary dictionary];eventCallback=callback;
        NSWindow *window=(__bridge NSWindow *)windowPointer;NSString *label=str(labelString);windows[label]=window;
        NSDictionary *req=[NSJSONSerialization JSONObjectWithData:[str(request) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];NSString *op=req[@"op"];
        NSDictionary *result=@{};
        if([op isEqualToString:@"init"])result=initialize(window,label,str(resources));
        // 前端在 init 之前就要決定語系，這兩個不需要引擎，必須排在引擎檢查之前。
        else if([op isEqualToString:@"set-strings"]){
            NSDictionary *strings=req[@"strings"];
            if([strings isKindOfClass:NSDictionary.class]){NSMutableDictionary *clean=[NSMutableDictionary dictionary];[strings enumerateKeysAndObjectsUsingBlock:^(id k,id v,BOOL *stop){if([k isKindOfClass:NSString.class]&&[v isKindOfClass:NSString.class])clean[k]=[v copy];}];uiStrings=[clean copy];}
            result=@{@"ok":@YES};
        }
        else if([op isEqualToString:@"preferred-languages"])result=@{@"languages":NSLocale.preferredLanguages ?: @[]};
        else if(!engine)result=@{@"error":@"原生 Ghostty 尚未初始化"};
        else if([op isEqualToString:@"pick-directory"]){
            NSOpenPanel *panel=[NSOpenPanel openPanel];panel.canChooseDirectories=YES;panel.canChooseFiles=NO;panel.allowsMultipleSelection=NO;panel.canCreateDirectories=YES;panel.prompt=L(@"native.chooseDirectory",@"Choose");panel.directoryURL=[NSURL fileURLWithPath:req[@"path"]];
            // Let AppKit own its modal event loop. Manually pumping only the
            // default run-loop mode starves mouse tracking while browsing.
            NSModalResponse response=[panel runModal];
            result=@{@"path":response==NSModalResponseOK?panel.URL.path:(id)NSNull.null};
        }
        else if([op isEqualToString:@"pick-file"]||[op isEqualToString:@"save-file"]){
            BOOL saving=[op isEqualToString:@"save-file"];NSSavePanel *panel=saving?[NSSavePanel savePanel]:[NSOpenPanel openPanel];
            if(![req[@"any"] boolValue]){UTType *json=[UTType typeWithFilenameExtension:@"json"];if(json)panel.allowedContentTypes=@[json];}
            if(saving){NSString *name=req[@"name"];if([name isKindOfClass:NSString.class])panel.nameFieldStringValue=name;}
            else{NSOpenPanel *open=(NSOpenPanel *)panel;open.canChooseFiles=YES;open.canChooseDirectories=NO;open.allowsMultipleSelection=NO;NSString *dir=req[@"dir"];if([dir isKindOfClass:NSString.class])open.directoryURL=[NSURL fileURLWithPath:dir isDirectory:YES];}
            NSModalResponse response=[panel runModal];
            result=@{@"path":response==NSModalResponseOK?panel.URL.path:(id)NSNull.null};
        }
        else if([op isEqualToString:@"cwd"]){HGSurface *s=surfaces[req[@"id"]];if(s){int pid=shellPid(s);struct proc_vnodepathinfo cwd={0};if(pid>0&&proc_pidinfo(pid,PROC_PIDVNODEPATHINFO,0,&cwd,sizeof(cwd))==sizeof(cwd)){NSString *p=str(cwd.pvi_cdir.vip_path);if(p.length&&![p isEqualToString:s.cwd]){s.cwd=p;emit(s.owner,@{@"type":@"cwd",@"id":s.identifier,@"path":p});}}result=@{@"cwd":s.cwd ?: @"",@"exited":@(ghostty_surface_process_exited(s.surface))};}}
        else if([op isEqualToString:@"idle-rules"]){NSMutableArray *list=[NSMutableArray array];id given=req[@"rules"];if([given isKindOfClass:[NSArray class]])for(id item in given)if([item isKindOfClass:[NSDictionary class]]&&[item[@"name"] isKindOfClass:[NSString class]])[list addObject:item];idleRules=list;}
        else if([op isEqualToString:@"all-info"]){NSMutableArray *running=[NSMutableArray array];BOOL confirm=NO;for(HGSurface *s in surfaces.allValues){if(s.tmux)continue;NSDictionary *info=processInfo(s);[running addObjectsFromArray:info[@"running"]];confirm|=[info[@"needsConfirm"] boolValue];}result=@{@"running":running,@"needsConfirm":@(confirm)};}
        else if([op isEqualToString:@"close-all"]){for(HGSurface *s in [surfaces.allValues copy]){NSDictionary *r=destroySurface(s,[req[@"force"] boolValue]);if(r[@"error"]){result=r;break;}}}
        else if([op isEqualToString:@"config"])result=configurationInfo();
        else if([op isEqualToString:@"reload"]){reloadConfig();result=configurationInfo();}
        else if([op isEqualToString:@"open-config"]){ghostty_action_s a={.tag=GHOSTTY_ACTION_OPEN_CONFIG};nativeAction(engine,(ghostty_target_s){.tag=GHOSTTY_TARGET_APP},a);}
        else if([op isEqualToString:@"open"]){
            NSString *identifier=req[@"id"],*path=req[@"path"];
            HGSurface *view=[[HGSurface alloc] initWithFrame:NSMakeRect(0,0,800,600)];[view registerForDraggedTypes:@[NSPasteboardTypeFileURL]];view.identifier=identifier;view.owner=label;view.tmux=[req[@"tmux"] boolValue];view.cwd=path;view.title=@"";view.marked=[[NSMutableAttributedString alloc] initWithString:@""];view.hidden=YES;
            NSView *web=findWebView(window.contentView);NSView *parent=web.superview ?: window.contentView;
            [parent addSubview:view positioned:NSWindowAbove relativeTo:web];surfaces[identifier]=view;
            ghostty_surface_config_s options=ghostty_surface_config_new();
            HGSurface *source=surfaces[req[@"source"]];if(source.surface)options=ghostty_surface_inherited_config(source.surface,[req[@"split"] boolValue]?GHOSTTY_SURFACE_CONTEXT_SPLIT:GHOSTTY_SURFACE_CONTEXT_TAB);
            NSString *command=req[@"command"];
            BOOL commandInShell=[req[@"commandInShell"] boolValue]&&command.length;
            options.platform_tag=GHOSTTY_PLATFORM_MACOS;options.platform.macos.nsview=(__bridge void *)view;options.userdata=(__bridge void *)view;options.working_directory=path.UTF8String;options.scale_factor=window.backingScaleFactor;
            // commandInShell：只開 shell，命令由前端等 shell 就緒後再送（建立時就送會在 shell 啟動前被丟掉）。
            if(command.length&&!commandInShell)options.command=command.UTF8String;
            // 環境變數（HIGHOSTTY_*）：libghostty 會複製字串，所以呼叫期間有效即可。
            NSDictionary *env=[req[@"env"] isKindOfClass:NSDictionary.class]?req[@"env"]:nil;
            ghostty_env_var_s *envVars=env.count?calloc(env.count,sizeof(ghostty_env_var_s)):NULL;size_t envCount=0;
            for(id key in env){id value=env[key];if(![key isKindOfClass:NSString.class]||![value isKindOfClass:NSString.class])continue;envVars[envCount].key=strdup([key UTF8String]);envVars[envCount].value=strdup([value UTF8String]);envCount++;}
            options.env_vars=envVars;options.env_var_count=envCount;
            view.surface=ghostty_surface_new(engine,&options);
            for(size_t i=0;i<envCount;i++){free((void *)envVars[i].key);free((void *)envVars[i].value);}free(envVars);
            view.wantsLayer=YES;view.layer.backgroundColor=[backgroundColor() colorWithAlphaComponent:numberConfig("background-opacity",1)].CGColor;
            if(!view.surface){[view removeFromSuperview];[surfaces removeObjectForKey:identifier];result=@{@"error":@"建立原生 Ghostty surface 失敗"};}else{
                [view syncSize];
                result=@{@"id":identifier,@"cwd":path};
            }
        }else if([op isEqualToString:@"layout"]){
            NSView *web=findWebView(window.contentView);NSArray *rects=req[@"rects"];
            double ratio=web.bounds.size.width/[req[@"viewportWidth"] doubleValue];if(!isfinite(ratio)||ratio<=0)ratio=1;
            observeWindowResize(window,label);
            // 視窗縮放才剛結束時，網頁還在用舊寬度排版送來的 layout 是過時的（比例換算不成立）；
            // 略過它，隨後網頁收到 resize 會送來正確的。期間終端機由 followWindowResize 跟隨。
            BOOL stale=fabs(ratio-1)>0.002&&CACurrentMediaTime()-lastResizeAt[label].doubleValue<0.25;
            if(!stale){
            // 先全部隱藏再逐一顯示：隱藏 first responder 會讓視窗失去焦點（AppKit 不會在重新顯示時還原），
            // 所以不是由 focus op 接著呼叫的 layout（尺寸變動、cwd 事件…）會把鍵盤焦點弄丟。記住它，布局後還原。
            HGSurface *keepFocus=[window.firstResponder isKindOfClass:[HGSurface class]]?(HGSurface *)window.firstResponder:nil;
            HGSurface *keepCopy=copyOnClear; // 隱藏時 AppKit 可能暫時把焦點交給別的終端機，這不算換終端機
            for(HGSurface *s in surfaces.allValues)if([s.owner isEqualToString:label]){s.hidden=YES;s.floating=NO;}
            NSMutableArray<HGSurface *> *placed=[NSMutableArray array];NSRect area=NSZeroRect;
            for(NSDictionary *r in rects){HGSurface *s=surfaces[r[@"id"]];if(!s||![s.owner isEqualToString:label])continue;s.suspended=[req[@"suspended"] boolValue];s.floating=[r[@"floating"] boolValue];
                s.layoutRect=NSMakeRect([r[@"x"] doubleValue]*ratio,[r[@"y"] doubleValue]*ratio,[r[@"width"] doubleValue]*ratio,[r[@"height"] doubleValue]*ratio);
                s.layoutWebSize=web.bounds.size;
                if(!s.floating)area=NSUnionRect(area,s.layoutRect);
                [placed addObject:s];
            }
            // 只有這次不顯示的才標成 occluded：引擎會立刻釋放它的 GPU 資源，要顯示的（由 placeSurface 標示）若短暫變成 false 會拆掉重建而閃爍。
            for(HGSurface *s in surfaces.allValues)if([s.owner isEqualToString:label]&&s.surface&&![placed containsObject:s])setOccluded(s,YES);
            // 浮動外框與終端機在同一次 layout 更新，拖曳時洞和終端機才不會錯開。
            NSDictionary *frame=[req[@"floatFrame"] isKindOfClass:NSDictionary.class]?req[@"floatFrame"]:nil;
            setCutout(label,@"float",@{@"x":@([frame[@"x"] doubleValue]*ratio),@"y":@([frame[@"y"] doubleValue]*ratio),@"width":@([frame[@"width"] doubleValue]*ratio),@"height":@([frame[@"height"] doubleValue]*ratio)});
            for(HGSurface *s in placed){s.layoutArea=area;placeSurface(s,web,s.layoutRect);}
            if(keepFocus&&!keepFocus.hidden&&window.firstResponder!=keepFocus){[window makeFirstResponder:keepFocus];copyOnClear=keepCopy;}
            }
        }else if([op isEqualToString:@"overlay-cutout"]){
            NSView *web=findWebView(window.contentView);
            NSString *slot=[req[@"slot"] isKindOfClass:NSString.class]?req[@"slot"]:@"default";
            setCutout(label,slot,req);
            for(HGSurface *s in surfaces.allValues)if([s.owner isEqualToString:label])applyCutout(s,web);
            // Palette closed: never leave the keyboard focus in the WebView, or surface-level bindings (⌘D…) stop working.
            if([req[@"restoreFocus"] boolValue]&&![req[@"width"] doubleValue]&&web&&window.firstResponder==web){HGSurface *f=focused(label);if(f&&!f.hidden)[window makeFirstResponder:f];}
        }else if([op isEqualToString:@"focus"]){HGSurface *s=surfaces[req[@"id"]];if(s&&!s.hidden&&window.firstResponder!=s)[window makeFirstResponder:s];}
        else if([op isEqualToString:@"focus-web"]){NSView *web=findWebView(window.contentView);if(web)[window makeFirstResponder:web];}
        else if([op isEqualToString:@"scan"]){result=scanSurfaces(req[@"ids"],req[@"agents"]);}
        else if([op isEqualToString:@"foreground"]){result=foregroundPrograms(req[@"ids"],req[@"panes"]);}
        else if([op isEqualToString:@"read"]){result=readSurface(surfaces[req[@"id"]],[req[@"scrollback"] boolValue]);}
        else if([op isEqualToString:@"key"]){
            @try{result=sendNamedKey(surfaces[req[@"id"]],[req[@"key"] isKindOfClass:NSString.class]?req[@"key"]:@"");}
            @catch(NSException *exception){result=@{@"error":[NSString stringWithFormat:@"送出按鍵失敗：%@ %@",exception.name,exception.reason]};}
        }
        else if([op isEqualToString:@"info"]){HGSurface *s=surfaces[req[@"id"]];result=s?processInfo(s):@{@"error":@"找不到終端機"};}
        else if([op isEqualToString:@"close"]){HGSurface *s=surfaces[req[@"id"]];result=s?destroySurface(s,[req[@"force"] boolValue]):@{@"closed":@YES};}
        else if([op isEqualToString:@"binding"]){HGSurface *s=surfaces[req[@"id"]];NSString *binding=req[@"action"];if(!s||!ghostty_surface_binding_action(s.surface,binding.UTF8String,[binding lengthOfBytesUsingEncoding:NSUTF8StringEncoding]))result=@{@"error":@"Ghostty 無法執行這個動作"};}
        else if([op isEqualToString:@"quick"]){toggleQuickTerminal(label);}
        else if([op isEqualToString:@"forget-window"]){[windows removeObjectForKey:label];}
        else if([op isEqualToString:@"insert-text"]){HGSurface *s=surfaces[req[@"id"]];NSString *text=req[@"text"];if(s.surface&&text.length)ghostty_surface_text(s.surface,text.UTF8String,[text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);else result=@{@"error":@"找不到終端機"};}
        else if([op hasPrefix:@"files-"])result=HGFilesCommand(window,req,^(NSDictionary *event){emit(label,event);});
        else result=@{@"error":@"未知原生指令"};
        NSData *data=[NSJSONSerialization dataWithJSONObject:result options:0 error:nil];NSString *json=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];return strdup(json.UTF8String ?: "{}");
    }
}
void hg_shutdown(void) {
    shuttingDown=YES;
    if(globalSource){CFRunLoopRemoveSource(CFRunLoopGetMain(),globalSource,kCFRunLoopCommonModes);CFRelease(globalSource);globalSource=NULL;}
    if(globalTap){CFMachPortInvalidate(globalTap);CFRelease(globalTap);globalTap=NULL;}
    if(localMonitor)[NSEvent removeMonitor:localMonitor];
    if(themeObserver)[NSDistributedNotificationCenter.defaultCenter removeObserver:themeObserver];
    for(id observer in observers)[NSNotificationCenter.defaultCenter removeObserver:observer];
    for(HGSurface *surface in surfaces.allValues)destroySurface(surface,YES);
    if(engine){ghostty_app_free(engine);engine=NULL;}if(config){ghostty_config_free(config);config=NULL;}
    [surfaces removeAllObjects];[windows removeAllObjects];
}
