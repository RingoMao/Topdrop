#import "TDWindowLayoutController.h"
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <ApplicationServices/ApplicationServices.h>
#import <math.h>

static NSString *layoutMode(BOOL builtIn, NSUInteger screenCount, NSSize size) {
    if (builtIn) return screenCount == 1 ? @"columns" : @"whole";
    return size.height > size.width ? @"rows" : @"columns";
}

static NSString *modeForScreen(NSScreen *screen, NSUInteger count) {
    NSNumber *number = screen.deviceDescription[@"NSScreenNumber"];
    return layoutMode(number && CGDisplayIsBuiltin(number.unsignedIntValue), count, screen.frame.size);
}

static NSArray<NSValue *> *regions(NSRect frame, NSString *mode) {
    NSInteger nx = [mode isEqual:@"columns"] ? 2 : 1;
    NSInteger ny = [mode isEqual:@"rows"] ? 2 : 1;
    NSMutableArray *result = [NSMutableArray array];
    for (NSInteger row=0; row<ny; row++) {
        for (NSInteger col=0; col<nx; col++) {
            CGFloat x0 = round(col * frame.size.width/nx), x1 = round((col+1) * frame.size.width/nx);
            CGFloat y0 = round(row * frame.size.height/ny), y1 = round((row+1) * frame.size.height/ny);
            [result addObject:[NSValue valueWithRect:NSMakeRect(frame.origin.x+x0,NSMaxY(frame)-y1,x1-x0,y1-y0)]];
        }
    }
    return result;
}
static CGPoint axOrigin(NSRect rect, CGFloat primaryTop) {
    return CGPointMake(NSMinX(rect), primaryTop-NSMaxY(rect));
}
static EventHotKeyRef bindKey(UInt32 key, UInt32 flags, UInt32 ident) {
    EventHotKeyRef ref = NULL;
    EventHotKeyID iden = {'Slt1', ident};
    return RegisterEventHotKey(key,flags,iden,GetApplicationEventTarget(),ident == 1 ? kEventHotKeyExclusive : 0,&ref)==noErr ? ref : NULL;
}
static AXUIElementRef attribute(AXUIElementRef element, CFStringRef name) {
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(element,name,&value)!=kAXErrorSuccess || !value) return NULL;
    if (CFGetTypeID(value)==AXUIElementGetTypeID()) return (AXUIElementRef)value;
    CFRelease(value);
    return NULL;
}
static AXError setValue(AXUIElementRef w, CFStringRef name, AXValueType type, const void *value) {
    AXValueRef wrapper = AXValueCreate(type,value);
    AXError error = AXUIElementSetAttributeValue(w,name,wrapper);
    CFRelease(wrapper);
    return error;
}

@interface SlotButton : NSButton
@property NSRect destination;
@property BOOL highlightsScreen;
@property NSTrackingArea *hoverArea;
@end
@implementation SlotButton
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.hoverArea) return;
    self.hoverArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingInVisibleRect|NSTrackingMouseEnteredAndExited|NSTrackingActiveAlways owner:self userInfo:nil];
    [self addTrackingArea:self.hoverArea];
}
- (void)mouseEntered:(NSEvent *)e { if (self.highlightsScreen) self.superview.layer.borderWidth=2;
    self.contentTintColor=NSColor.controlAccentColor; self.layer.backgroundColor=[NSColor.controlAccentColor colorWithAlphaComponent:0.28].CGColor; }
- (void)mouseExited:(NSEvent *)e { if (self.highlightsScreen) self.superview.layer.borderWidth=0;
    self.contentTintColor=NSColor.labelColor; self.layer.backgroundColor=[NSColor.labelColor colorWithAlphaComponent:0.09].CGColor; }
@end

@interface TDWindowLayoutController () {
    EventHandlerRef handler;
    EventHotKeyRef trigger, escapeKey;
    AXUIElementRef target;
}

@property NSPanel *panel;
@property id outsideMonitor;

- (void)toggle;
- (void)dismiss;
@end

static OSStatus hotkey(EventHandlerCallRef next, EventRef event, void *context) {
    EventHotKeyID key;
    if (GetEventParameter(event,kEventParamDirectObject,typeEventHotKeyID,NULL,sizeof(key),NULL,&key)!=noErr || key.signature!='Slt1') return eventNotHandledErr;
    TDWindowLayoutController *s=(__bridge TDWindowLayoutController *)context;
    if (key.id==1) [s toggle]; else [s dismiss];
    return noErr;
}
@implementation TDWindowLayoutController
- (void)start {
    if (handler) return;
    EventTypeSpec event={kEventClassKeyboard,kEventHotKeyPressed};
    InstallApplicationEventHandler(hotkey,1,&event,(__bridge void *)self,&handler);
    [self retry];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(displaysChanged:) name:NSApplicationDidChangeScreenParametersNotification object:nil];
}
- (void)stop {
    [self dismiss];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (trigger) { UnregisterEventHotKey(trigger); trigger = NULL; }
    if (handler) { RemoveEventHandler(handler); handler = NULL; }
}
- (void)retry { if (!trigger) trigger=bindKey(kVK_ANSI_Period,cmdKey|shiftKey,1); }
- (void)displaysChanged:(NSNotification *)n { [self dismiss]; }
- (void)showSettings {
    NSMenu *menu = [NSMenu new];
    [self retry];
    NSMenuItem *state=[menu addItemWithTitle:trigger?@"窗口布局    ⇧⌘.":@"⇧⌘. 被占用 · 点击重试" action:trigger?NULL:@selector(retry) keyEquivalent:@""];
    state.target=self;
    if (!AXIsProcessTrusted()) [menu addItemWithTitle:@"授予辅助功能权限…" action:@selector(authorize) keyEquivalent:@""].target=self;
    [menu addItem:NSMenuItem.separatorItem];
    NSArray<NSScreen *> *screens = NSScreen.screens;
    for (NSScreen *screen in screens) {
        NSString *mode = modeForScreen(screen, screens.count);
        NSString *detail = [mode isEqual:@"whole"] ? @"整屏" : [mode isEqual:@"rows"] ? @"上下 · 整屏" : @"左右 · 整屏";
        [menu addItemWithTitle:[NSString stringWithFormat:@"%@　%@", screen.localizedName, detail] action:NULL keyEquivalent:@""];
    }
    [menu popUpMenuPositioningItem:nil atLocation:NSEvent.mouseLocation inView:nil];
}
- (void)authorize {
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge NSString *)kAXTrustedCheckOptionPrompt:@YES});
}
- (void)dismiss {
    [self.panel orderOut:nil]; self.panel=nil;
    if (target) { CFRelease(target); target=NULL; }
    if (escapeKey) { UnregisterEventHotKey(escapeKey); escapeKey=NULL; }
    if (self.outsideMonitor) { [NSEvent removeMonitor:self.outsideMonitor]; self.outsideMonitor=nil; }
}
- (void)place:(SlotButton *)sender {
    if (!target || !NSScreen.screens.count) { [self dismiss]; return; }
    NSRect r=sender.destination;
    CGPoint pos=axOrigin(r,NSMaxY(NSScreen.screens.firstObject.frame));
    CGSize size=r.size;
    // A window can be clamped to its old display during the first move.
    setValue(target,kAXPositionAttribute,kAXValueCGPointType,&pos);
    AXError sized=setValue(target,kAXSizeAttribute,kAXValueCGSizeType,&size);
    AXError moved=setValue(target,kAXPositionAttribute,kAXValueCGPointType,&pos);
    if (sized!=kAXErrorSuccess || moved!=kAXErrorSuccess) NSBeep();
    [self dismiss];
}
- (void)toggle {
    if (self.panel) { [self dismiss]; return; }
    if (!AXIsProcessTrusted()) { [self authorize]; return; }
    NSRunningApplication *front=NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!front || front.processIdentifier==NSProcessInfo.processInfo.processIdentifier) { NSBeep(); return; }
    AXUIElementRef app=AXUIElementCreateApplication(front.processIdentifier);
    AXUIElementSetMessagingTimeout(app,0.25f);
    target=attribute(app,kAXFocusedWindowAttribute); CFRelease(app);
    if (!target) { NSBeep(); return; }
    AXUIElementSetMessagingTimeout(target,0.25f);
    [self showPanel:front.localizedName];
}
- (void)addButton:(NSString *)title frame:(NSRect)frame destination:(NSRect)destination
           screen:(NSScreen *)screen card:(NSView *)card whole:(BOOL)whole {
    SlotButton *button = [[SlotButton alloc] initWithFrame:frame];
    button.title = title;
    button.toolTip = [NSString stringWithFormat:@"%@ · %@", screen.localizedName, title];
    button.destination = destination;
    button.highlightsScreen = whole;
    button.target = self;
    button.action = @selector(place:);
    button.bordered = NO;
    button.wantsLayer = YES;
    button.layer.cornerRadius = 5;
    button.layer.backgroundColor = [NSColor.labelColor colorWithAlphaComponent:0.09].CGColor;
    [card addSubview:button];
}
- (void)showPanel:(NSString *)name {
    NSArray<NSScreen *> *screens=NSScreen.screens;
    if (!screens.count) { [self dismiss]; return; }
    NSScreen *host=screens.firstObject; NSRect map=host.frame;
    for (NSScreen *s in screens) {
        map=NSUnionRect(map,s.frame);
        if (NSPointInRect(NSEvent.mouseLocation,s.frame)) host=s;
    }
    NSRect available=host.visibleFrame;
    CGFloat scale=MIN(MIN(700,available.size.width-48)/map.size.width, MIN(380,available.size.height-88)/map.size.height);
    NSSize size=NSMakeSize(MAX(220,map.size.width*scale+24),map.size.height*scale+56);
    NSRect box=NSMakeRect(NSMidX(available)-size.width/2,NSMidY(available)-size.height/2,size.width,size.height);
    NSPanel *p=[[NSPanel alloc] initWithContentRect:box styleMask:NSWindowStyleMaskBorderless|NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
    self.panel=p; p.level=NSPopUpMenuWindowLevel; p.opaque=NO; p.backgroundColor=NSColor.clearColor; p.hasShadow=YES; p.hidesOnDeactivate=NO;
    p.collectionBehavior=NSWindowCollectionBehaviorCanJoinAllSpaces|NSWindowCollectionBehaviorFullScreenAuxiliary;
    NSVisualEffectView *view=[[NSVisualEffectView alloc] initWithFrame:(NSRect){NSZeroPoint,size}];
    view.material=NSVisualEffectMaterialPopover; view.state=NSVisualEffectStateActive; view.wantsLayer=YES; view.layer.cornerRadius=14; view.layer.masksToBounds=YES; p.contentView=view;
    NSTextField *title=[NSTextField labelWithString:name ?: @"窗口布局"];
    title.font=[NSFont boldSystemFontOfSize:16]; title.frame=NSMakeRect(15,size.height-32,size.width-30,22); [view addSubview:title];
    for (NSScreen *s in screens) {
        NSRect f=s.frame;
        NSRect tile=NSMakeRect((size.width-map.size.width*scale)/2+(NSMinX(f)-NSMinX(map))*scale,12+(NSMinY(f)-NSMinY(map))*scale,f.size.width*scale,f.size.height*scale);
        NSView *card = [[NSView alloc] initWithFrame:NSInsetRect(tile, 2, 2)];
        card.wantsLayer = YES;
        card.layer.cornerRadius = 8;
        card.layer.backgroundColor = [NSColor.labelColor colorWithAlphaComponent:0.05].CGColor;
        card.layer.borderColor = NSColor.controlAccentColor.CGColor;
        [view addSubview:card];

        NSString *mode = modeForScreen(s, screens.count);
        BOOL split = ![mode isEqual:@"whole"];
        CGFloat header = MIN(25, NSHeight(card.bounds) / 3);
        CGFloat pill = split ? MIN(49, NSWidth(card.bounds) * 0.45) : 0;
        NSRect body = NSMakeRect(0, 0, NSWidth(card.bounds), NSHeight(card.bounds)-header);
        NSTextField *label = [NSTextField labelWithString:s.localizedName];
        label.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        label.frame = NSMakeRect(7, NSMaxY(body)+(header-15)/2, MAX(0,NSWidth(body)-14-pill), 15);
        [card addSubview:label];

        NSArray *cells = regions(body, mode);
        NSArray *destinations = regions(s.visibleFrame, mode);
        NSArray *labels = [mode isEqual:@"rows"] ? @[@"上", @"下"] : split ? @[@"左", @"右"] : @[@"整屏"];
        for (NSUInteger i=0; i<cells.count; i++) {
            [self addButton:labels[i] frame:NSInsetRect([cells[i] rectValue], 2, 2)
                destination:[destinations[i] rectValue] screen:s card:card whole:!split];
        }
        if (split) {
            NSRect button = NSMakeRect(NSWidth(body)-pill-3, NSMaxY(body)+2, pill, header-4);
            [self addButton:@"整屏" frame:button destination:s.visibleFrame screen:s card:card whole:YES];
        }
    }
    [p orderFrontRegardless];
    escapeKey=bindKey(kVK_Escape,0,2);
    __weak TDWindowLayoutController *weakSelf=self;
    self.outsideMonitor=[NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown|NSEventMaskRightMouseDown handler:^(NSEvent *event){ [weakSelf dismiss]; }];
}
@end
