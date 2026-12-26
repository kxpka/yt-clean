// ytclean: дополнения поверх youmod (tonwalter888/youmod, gplv3).
// youmod даёт рекламу, фон, шортсы в ленте и прочее; здесь — блок-лист каналов, пин-код на настройки,
// шортсы в поиске/каналах/похожих и открытие шортсов как обычных видео.
// фильтрация ленты и поиск @handle в данных сделаны по образцу youmod.

#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <YouTubeHeader/YTInnerTubeCollectionViewController.h>
#import <YouTubeHeader/YTIItemSectionRenderer.h>
#import <YouTubeHeader/YTIItemSectionSupportedRenderers.h>
#import <YouTubeHeader/YTIShelfRenderer.h>
#import <YouTubeHeader/YTIShelfSupportedRenderers.h>
#import <YouTubeHeader/YTIHorizontalListRenderer.h>
#import <YouTubeHeader/YTIHorizontalListSupportedRenderers.h>
#import <YouTubeHeader/YTIElementRenderer.h>
#import <YouTubeHeader/YTActionSheetAction.h>
#import <YouTubeHeader/YTToastResponderEvent.h>
#import <YouTubeHeader/YTUIUtils.h>
#import <YouTubeHeader/YTPlayerViewController.h>
#import <YouTubeHeader/YTSettingsViewController.h>
#import <YouTubeHeader/YTCommandResponderEvent.h>
#import <YouTubeHeader/YTIIcon.h>
#import <YouTubeHeader/YTIPivotBarRenderer.h>
#import <YouTubeHeader/YTIPivotBarSupportedRenderers.h>
#import <YouTubeHeader/YTIPivotBarIconOnlyItemRenderer.h>

@interface YTInnerTubeCollectionViewController (ytt)
- (void)displaySectionsWithReloadingSectionControllerByRenderer:(id)renderer;
@end

@interface YTPlayerViewController (ytt)
- (void)pause;
@end

@interface YTMenuController : NSObject
@end

@interface YTPivotBarView : UIView
@end

@interface YTFloatingPivotBarView : UIView
@end

@interface YTICommand (ytt)
- (BOOL)hasReelWatchEndpoint;
@end

#define ytt_defaults [NSUserDefaults standardUserDefaults]
static NSString *const ytt_no_shorts_key = @"ytt_noShorts";
static NSString *const ytt_blocked_key = @"ytt_blockedChannels"; // массив @handle в нижнем регистре
static NSString *const ytt_pin_key = @"ytt_pinHash";             // sha256 пин-кода

static NSMutableDictionary<NSString *, NSString *> *ytt_handles; // id видео -> @handle ("" если не найден)
static NSMutableSet<NSString *> *ytt_pending;
static NSString *ytt_blocked_video;
static BOOL ytt_unlocked;

#pragma mark - общее

static NSArray<NSString *> *ytt_blocked(void) { return [ytt_defaults stringArrayForKey:ytt_blocked_key] ?: @[]; }

static void ytt_set_blocked(NSString *handle, BOOL blocked) {
    NSMutableArray *list = [ytt_blocked() mutableCopy];
    [list removeObject:handle];
    if (blocked) [list addObject:handle];
    [ytt_defaults setObject:list forKey:ytt_blocked_key];
    ytt_blocked_video = nil;
}

// всплывашка youmod рисуется в своём окне поверх любого экрана. YTToastResponderEvent идёт по цепочке
// ответчиков youtube: с окна мода (оно не ответчик youtube) приложение падало, поэтому он — только запасной
static void ytt_toast(NSString *text) {
    static void (*youmod_toast)(NSString *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ youmod_toast = (void (*)(NSString *))dlsym(RTLD_DEFAULT, "YouModSendToast"); });
    if (youmod_toast) { youmod_toast(text); return; }
    @try {
        id responder = nil;
        for (UIViewController *vc = [%c(YTUIUtils) topViewControllerForPresenting]; vc && !responder; vc = vc.parentViewController ?: vc.presentingViewController)
            if ([vc respondsToSelector:@selector(parentResponder)]) responder = vc;
        if (responder) [[%c(YTToastResponderEvent) eventWithMessage:text firstResponder:responder] send];
        else NSLog(@"[ytclean] %@", text);
    } @catch (NSException *e) {
        NSLog(@"[ytclean] всплывашка не показана: %@", e);
    }
}

static NSString *ytt_cache_path(void) {
    return [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"ytt_handles.plist"];
}

static NSString *ytt_cached_handle(NSString *video_id) {
    @synchronized (ytt_handles) { return ytt_handles[video_id]; }
}

// @handle канала по id видео: oembed youtube, результат кэшируется
static void ytt_fetch_handle(NSString *video_id, void (^done)(NSString *handle)) {
    NSString *cached = ytt_cached_handle(video_id);
    if (cached) { done(cached.length ? cached : nil); return; }
    NSString *url = [NSString stringWithFormat:@"https://www.youtube.com/oembed?format=json&url=https%%3A%%2F%%2Fwww.youtube.com%%2Fwatch%%3Fv%%3D%@", video_id];
    [[NSURLSession.sharedSession dataTaskWithURL:[NSURL URLWithString:url] completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *author = [json isKindOfClass:NSDictionary.class] ? json[@"author_url"] : nil;
        NSString *handle = [author isKindOfClass:NSString.class] ? author.lastPathComponent : nil;
        handle = (handle.stringByRemovingPercentEncoding ?: handle).lowercaseString;
        if (![handle hasPrefix:@"@"]) handle = nil;
        if (!error) @synchronized (ytt_handles) { ytt_handles[video_id] = handle ?: @""; }
        dispatch_async(dispatch_get_main_queue(), ^{ done(handle); });
    }] resume];
}

static NSString *ytt_text(NSData *data) {
    return [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding] ?: @"";
}

// id видео по превью; если видео несколько (плейлист, микс) — nil
static NSString *ytt_video_id(NSString *text) {
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ re = [NSRegularExpression regularExpressionWithPattern:@"i\\.ytimg\\.com/vi(?:_webp)?/([A-Za-z0-9_-]{11})/" options:0 error:nil]; });
    NSString *found = nil;
    for (NSTextCheckingResult *match in [re matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
        NSString *candidate = [text substringWithRange:[match rangeAtIndex:1]];
        if (found && ![found isEqualToString:candidate]) return nil;
        found = candidate;
    }
    return found;
}

// строки вида "/@handle" внутри protobuf (длина строки стоит перед ней)
static NSSet<NSString *> *ytt_handles_in(NSData *data) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSMutableSet *handles = [NSMutableSet set];
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/? "];
    for (NSUInteger i = 1; i + 2 < data.length; i++) {
        if (bytes[i] != '/' || bytes[i + 1] != '@') continue;
        NSUInteger length = bytes[i - 1];
        if (i >= 2 && bytes[i - 2] >= 0x80 && length > 0 && length < 8) length = (bytes[i - 2] & 0x7f) | (length << 7);
        if (length < 3 || length > data.length - i) continue;
        NSString *handle = [[NSString alloc] initWithBytes:bytes + i + 1 length:length - 1 encoding:NSUTF8StringEncoding];
        if (!handle || [handle rangeOfCharacterFromSet:bad].location != NSNotFound) continue;
        [handles addObject:(handle.stringByRemovingPercentEncoding ?: handle).lowercaseString];
    }
    return handles;
}

#pragma mark - метки шортса в данных карточки

// байты, с которых начинается reelWatchEndpoint (команда открытия шортса) внутри данных; узнаём у самого youtube
static NSData *ytt_reel_tag;

static void ytt_init_reel_tag(void) {
    @try {
        Class command_class = %c(YTICommand), endpoint_class = NSClassFromString(@"YTIReelWatchEndpoint");
        if (!command_class || !endpoint_class || ![command_class instancesRespondToSelector:@selector(setReelWatchEndpoint:)]) return;
        GPBMessage *endpoint = [endpoint_class new];
        [endpoint setValue:@"ytcleanAAAA" forKey:@"videoId"];
        YTICommand *command = [command_class new];
        command.reelWatchEndpoint = (YTIReelWatchEndpoint *)endpoint;
        NSData *data = [command data];
        NSRange found = [data rangeOfData:[@"\x0a\x0bytcleanAAAA" dataUsingEncoding:NSISOLatin1StringEncoding] options:0 range:NSMakeRange(0, data.length)];
        if (found.location == NSNotFound || found.location < 2 || found.location > 6) return;
        ytt_reel_tag = [data subdataWithRange:NSMakeRange(0, found.location - 1)]; // тег поля без байта длины
    } @catch (NSException *e) {
        NSLog(@"[ytclean] метка reelWatchEndpoint не найдена: %@", e);
    }
}

// в данных есть команда «открыть шортс»: тег reelWatchEndpoint, длина, затем поле videoId (0x0a 0x0b)
static BOOL ytt_has_reel_command(NSData *data) {
    if (!ytt_reel_tag.length) return NO;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger length = data.length, from = 0;
    while (from < length) {
        NSRange found = [data rangeOfData:ytt_reel_tag options:0 range:NSMakeRange(from, length - from)];
        if (found.location == NSNotFound) return NO;
        NSUInteger i = NSMaxRange(found);
        while (i < length && i < NSMaxRange(found) + 3 && (bytes[i] & 0x80)) i++; // длина — varint
        if (i + 2 < length && bytes[i + 1] == 0x0a && bytes[i + 2] == 0x0b) return YES;
        from = found.location + 1;
    }
    return NO;
}

// признаки шортса в данных одной карточки: ссылка /shorts/, вертикальное превью (oar*), команда шортса
static BOOL ytt_data_is_short(NSData *data, NSString *text) {
    return [text containsString:@"/shorts/"] || [text containsString:@"/oar"] || ytt_has_reel_command(data);
}

#pragma mark - вырезание карточек шортсов из карусели (вкладка «вы» → история и т.п.)

// карусель часто приходит одним элементом, внутри которого все карточки. разбираем protobuf,
// ищем повторяющееся поле, где каждая запись — карточка своего видео, и выкидываем записи-шортсы.
// если что-то не разбирается — данные не трогаем.

static BOOL ytt_read_varint(const uint8_t *bytes, NSUInteger length, NSUInteger *pos, uint64_t *out) {
    uint64_t value = 0;
    for (int shift = 0; *pos < length && shift < 64; shift += 7) {
        uint8_t c = bytes[(*pos)++];
        value |= (uint64_t)(c & 0x7f) << shift;
        if (!(c & 0x80)) { *out = value; return YES; }
    }
    return NO;
}

static void ytt_write_varint(NSMutableData *data, uint64_t value) {
    do {
        uint8_t c = value & 0x7f;
        value >>= 7;
        if (value) c |= 0x80;
        [data appendBytes:&c length:1];
    } while (value);
}

typedef struct { NSUInteger start, key_end, payload, payload_length, end; uint64_t number; int wire; } ytt_field;

static NSData *ytt_fields(NSData *data) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger length = data.length, pos = 0;
    NSMutableData *fields = [NSMutableData data];
    while (pos < length) {
        ytt_field f = { .start = pos };
        uint64_t key;
        if (!ytt_read_varint(bytes, length, &pos, &key) || (key >> 3) == 0) return nil;
        f.number = key >> 3; f.wire = key & 7; f.key_end = pos;
        uint64_t value;
        switch (f.wire) {
            case 0: if (!ytt_read_varint(bytes, length, &pos, &value)) return nil; break;
            case 1: if (length - pos < 8) return nil; pos += 8; break;
            case 5: if (length - pos < 4) return nil; pos += 4; break;
            case 2:
                if (!ytt_read_varint(bytes, length, &pos, &value) || value > length - pos) return nil;
                f.payload = pos; f.payload_length = (NSUInteger)value; pos += value;
                break;
            default: return nil;
        }
        f.end = pos;
        [fields appendBytes:&f length:sizeof f];
    }
    return fields;
}

// возвращает изменённые данные или nil, если менять нечего
static NSData *ytt_strip_shorts(NSData *data, int depth) {
    if (depth > 30 || data.length < 4) return nil;
    NSData *parsed = ytt_fields(data);
    if (!parsed) return nil;
    const ytt_field *fields = (const ytt_field *)parsed.bytes;
    NSUInteger count = parsed.length / sizeof(ytt_field);

    // группы записей с одним номером поля
    NSMutableDictionary<NSNumber *, NSMutableIndexSet *> *groups = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < count; i++) {
        if (fields[i].wire != 2) continue;
        NSMutableIndexSet *group = groups[@(fields[i].number)] ?: (groups[@(fields[i].number)] = [NSMutableIndexSet indexSet]);
        [group addIndex:i];
    }

    NSMutableIndexSet *drop = [NSMutableIndexSet indexSet];
    for (NSMutableIndexSet *group in groups.allValues) {
        if (group.count < 2) continue;
        NSMutableSet *ids = [NSMutableSet set];
        NSMutableIndexSet *shorts = [NSMutableIndexSet indexSet];
        __block BOOL cards = YES;
        [group enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
            NSData *entry = [data subdataWithRange:NSMakeRange(fields[i].payload, fields[i].payload_length)];
            NSString *text = ytt_text(entry);
            NSString *video_id = ytt_video_id(text);
            if (!video_id) { cards = NO; *stop = YES; return; } // запись — не карточка одного видео
            [ids addObject:video_id];
            if (ytt_data_is_short(entry, text)) [shorts addIndex:i];
        }];
        if (cards && ids.count >= 2) [drop addIndexes:shorts]; // это список разных видео — убираем шортсы
    }

    NSMutableDictionary<NSNumber *, NSData *> *replaced = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < count; i++) {
        if (fields[i].wire != 2 || fields[i].payload_length < 4 || [drop containsIndex:i]) continue;
        NSData *entry = [data subdataWithRange:NSMakeRange(fields[i].payload, fields[i].payload_length)];
        if (!ytt_data_is_short(entry, ytt_text(entry))) continue; // внутри нет шортсов — не спускаемся
        NSData *stripped = ytt_strip_shorts(entry, depth + 1);
        if (stripped) replaced[@(i)] = stripped;
    }
    if (!drop.count && !replaced.count) return nil;

    NSMutableData *result = [NSMutableData dataWithCapacity:data.length];
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    for (NSUInteger i = 0; i < count; i++) {
        if ([drop containsIndex:i]) continue;
        NSData *stripped = replaced[@(i)];
        if (!stripped) { [result appendBytes:bytes + fields[i].start length:fields[i].end - fields[i].start]; continue; }
        [result appendBytes:bytes + fields[i].start length:fields[i].key_end - fields[i].start];
        ytt_write_varint(result, stripped.length);
        [result appendData:stripped];
    }
    return result;
}

static const void *ytt_stripped_key = &ytt_stripped_key;

%hook YTIElementRenderer
- (NSData *)elementData {
    NSData *data = %orig;
    // геттер зовётся для каждого элемента интерфейса, часто на главном потоке — огромные данные не разбираем
    if (![data isKindOfClass:NSData.class] || data.length < 64 || data.length > 4 * 1024 * 1024 || ![ytt_defaults boolForKey:ytt_no_shorts_key]) return data;
    NSArray *cached = objc_getAssociatedObject(self, ytt_stripped_key); // @[исходные данные, результат]
    if (cached.firstObject == data) return cached.lastObject;
    NSData *result = data;
    @try {
        NSString *text = ytt_text(data);
        // сначала дешёвый поиск меток шортса, регулярка по id видео — только если они есть
        if (ytt_data_is_short(data, text) && !ytt_video_id(text)) result = ytt_strip_shorts(data, 0) ?: data;
    } @catch (NSException *e) {
        NSLog(@"[ytclean] карусель не обработана: %@", e);
    }
    objc_setAssociatedObject(self, ytt_stripped_key, @[data, result], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}
%end

#pragma mark - фильтр ленты, поиска, каналов, похожих видео

// item — элемент списка целиком (в нём может быть не только elementRenderer), data/text — его данные
static BOOL ytt_is_shorts(id item, NSData *data, NSString *text) {
    // карусель из нескольких видео целиком не прячем — шортсы из неё вырезает хук elementData
    BOOL several = !ytt_video_id(text) && [text containsString:@"i.ytimg.com/vi"];
    if (!several && ytt_data_is_short(data, text)) return YES;
    NSString *description = [item description];
    for (NSString *mark in @[@"shorts_shelf", @"shorts-shelf", @"shorts_grid", @"shorts-grid", @"shorts_video_cell", @"shorts_lockup", @"reel_shelf", @"reel_item", @"reel_watch_endpoint", @"youtube_shorts_24", @"history-shorts-shelf-item"])
        if ([description containsString:mark]) return YES;
    // шортс в истории просмотров — обычная строка видео, но с пометкой reel
    if ([description containsString:@"compact_video.eml"] && [description containsString:@"reel"]) return YES;
    return NO;
}

static BOOL ytt_should_hide(id item, NSSet *blocked, NSMutableSet *unknown) {
    BOOL no_shorts = [ytt_defaults boolForKey:ytt_no_shorts_key];
    YTIElementRenderer *renderer = [item respondsToSelector:@selector(elementRenderer)] ? [item elementRenderer] : nil;
    if (![renderer isKindOfClass:%c(YTIElementRenderer)]) {
        // не карточка (например, полка reel) — проверяем только на шортсы
        if (!no_shorts || ![item isKindOfClass:%c(GPBMessage)]) return NO;
        NSData *item_data = [(GPBMessage *)item data];
        return ytt_is_shorts(item, item_data, ytt_text(item_data));
    }
    NSData *data = [renderer data];
    NSString *text = ytt_text(data);
    if (no_shorts && ytt_is_shorts(renderer, data, text)) return YES;
    if (!blocked.count) return NO;
    NSString *video_id = ytt_video_id(text);
    if (!video_id) return NO;
    NSSet *handles = ytt_handles_in(data);
    if (handles.count) return [handles intersectsSet:blocked];
    NSString *handle = ytt_cached_handle(video_id);
    if (!handle) [unknown addObject:video_id];
    return handle.length && [blocked containsObject:handle];
}

static NSArray *ytt_filter(YTInnerTubeCollectionViewController *controller, NSArray *sections) {
    NSSet *blocked = [NSSet setWithArray:ytt_blocked()];
    if (!sections.count || (!blocked.count && ![ytt_defaults boolForKey:ytt_no_shorts_key])) return sections;
    NSMutableSet *unknown = [NSMutableSet set];
    NSMutableArray *result = [sections mutableCopy];
    [result removeObjectsAtIndexes:[result indexesOfObjectsPassingTest:^BOOL(id section, NSUInteger idx, BOOL *stop) {
        NSMutableArray *items = nil;
        if ([section isKindOfClass:%c(YTIItemSectionRenderer)]) items = ((YTIItemSectionRenderer *)section).contentsArray;
        else if ([section isKindOfClass:%c(YTIShelfRenderer)]) items = ((YTIShelfRenderer *)section).content.horizontalListRenderer.itemsArray;
        if (!items.count) return NO;
        [items removeObjectsAtIndexes:[items indexesOfObjectsPassingTest:^BOOL(id item, NSUInteger i, BOOL *s) {
            return ytt_should_hide(item, blocked, unknown);
        }]];
        return items.count == 0;
    }]];

    // у части карточек нет @handle — узнаём канал по id видео и перерисовываем, если нашёлся заблокированный
    @synchronized (ytt_pending) { [unknown minusSet:ytt_pending]; [ytt_pending unionSet:unknown]; }
    if (unknown.count) {
        __weak YTInnerTubeCollectionViewController *weak = controller;
        dispatch_group_t group = dispatch_group_create();
        __block BOOL found = NO;
        for (NSString *video_id in unknown) {
            dispatch_group_enter(group);
            ytt_fetch_handle(video_id, ^(NSString *handle) {
                @synchronized (ytt_pending) { [ytt_pending removeObject:video_id]; }
                if (handle && [blocked containsObject:handle]) found = YES;
                dispatch_group_leave(group);
            });
        }
        dispatch_group_notify(group, dispatch_get_main_queue(), ^{
            if (found) [weak displaySectionsWithReloadingSectionControllerByRenderer:nil];
        });
    }
    return result;
}

// фильтр не должен ронять приложение: если в этой версии youtube нет поля или данные другие — ничего не трогаем
static NSArray *ytt_safe_filter(YTInnerTubeCollectionViewController *controller, NSArray *sections) {
    if (![sections isKindOfClass:NSArray.class]) return sections;
    @try { return ytt_filter(controller, sections); }
    @catch (NSException *e) { NSLog(@"[yttweak] фильтр пропущен: %@", e); return sections; }
}

%hook YTInnerTubeCollectionViewController
- (void)displaySectionsWithReloadingSectionControllerByRenderer:(id)renderer {
    if (class_getInstanceVariable(object_getClass(self), "_sectionRenderers")) {
        @try {
            NSArray *sections = [self valueForKey:@"_sectionRenderers"];
            NSArray *filtered = ytt_safe_filter(self, sections);
            if (filtered != sections) [self setValue:filtered forKey:@"_sectionRenderers"];
        } @catch (NSException *e) { NSLog(@"[yttweak] _sectionRenderers недоступен: %@", e); }
    }
    %orig;
}
- (void)addSectionsFromArray:(NSArray *)array {
    %orig(ytt_safe_filter(self, array));
}
%end

#pragma mark - кнопка «заблокировать канал» в меню видео

// самый частый id видео в данных пунктов меню
static NSString *ytt_menu_video_id(NSArray *renderers) {
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ re = [NSRegularExpression regularExpressionWithPattern:@"(?:/vi(?:_webp)?/|watch\\?v=|\\x0a\\x0b)([A-Za-z0-9_-]{11})" options:0 error:nil]; });
    NSCharacterSet *upper_or_digit = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"];
    NSCountedSet *found = [NSCountedSet set];
    for (id renderer in renderers) {
        if (![renderer isKindOfClass:%c(GPBMessage)]) continue;
        NSString *text = ytt_text([(GPBMessage *)renderer data]);
        for (NSTextCheckingResult *match in [re matchesInString:text options:0 range:NSMakeRange(0, text.length)]) {
            NSString *candidate = [text substringWithRange:[match rangeAtIndex:1]];
            if ([candidate rangeOfCharacterFromSet:upper_or_digit].location != NSNotFound) [found addObject:candidate]; // отсекаем "menu_button" и т.п.
        }
    }
    NSString *best = nil;
    for (NSString *candidate in found) if (!best || [found countForObject:candidate] > [found countForObject:best]) best = candidate;
    return best;
}

%hook YTMenuController
- (NSMutableArray *)actionsForRenderers:(NSMutableArray *)renderers fromView:(UIView *)fromView entry:(id)entry shouldLogItems:(BOOL)shouldLogItems firstResponder:(id)firstResponder {
    NSMutableArray *actions = %orig;
    NSString *video_id = nil;
    @try { video_id = ytt_menu_video_id(renderers); } @catch (NSException *e) { return actions; }
    if (!video_id || ![actions isKindOfClass:NSMutableArray.class]) return actions;
    UIImage *icon = [UIImage systemImageNamed:@"nosign" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:18]];
    [actions addObject:[%c(YTActionSheetAction) actionWithTitle:@"заблокировать канал" iconImage:icon style:0 handler:^(YTActionSheetAction *action) {
        ytt_fetch_handle(video_id, ^(NSString *handle) {
            if (!handle) { ytt_toast(@"не удалось определить канал"); return; }
            ytt_set_blocked(handle, YES);
            ytt_toast([NSString stringWithFormat:@"%@ заблокирован, обновите ленту", handle]);
        });
    }]];
    return actions;
}
%end

#pragma mark - видео заблокированного канала не воспроизводится (в т.ч. по прямой ссылке)

%hook YTPlayerViewController
- (void)playbackController:(id)controller didActivateVideo:(id)video withPlaybackData:(id)data {
    %orig;
    ytt_blocked_video = nil;
    self.view.alpha = 1;
    NSString *video_id = self.contentVideoID;
    NSArray *blocked = ytt_blocked();
    if (!video_id || !blocked.count) return;
    __weak YTPlayerViewController *weak = self;
    ytt_fetch_handle(video_id, ^(NSString *handle) {
        if (!handle || ![blocked containsObject:handle] || ![weak.contentVideoID isEqualToString:video_id]) return;
        ytt_blocked_video = video_id;
        [weak pause];
        weak.view.alpha = 0;
        ytt_toast([NSString stringWithFormat:@"канал %@ в блок-листе", handle]);
    });
}
- (void)singleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;
    if (ytt_blocked_video && [self.contentVideoID isEqualToString:ytt_blocked_video]) [self pause];
}
%end

#pragma mark - пин-код на настройки

static NSString *ytt_sha256(NSString *string) {
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

// окно показываем на самом верхнем видимом экране: раздел настроек открыт поверх корневых,
// и если показывать на корневом (он скрыт), ios молча ничего не покажет
static UIViewController *ytt_top(UIViewController *fallback) {
    UIViewController *top = fallback.viewIfLoaded.window ? fallback : nil;
    if (!top) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) if (window.isKeyWindow) top = window.rootViewController;
        }
    }
    if (!top) top = [%c(YTUIUtils) topViewControllerForPresenting];
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) top = top.presentedViewController;
    return top ?: fallback;
}

static void ytt_ask(UIViewController *presenter, NSString *title, NSString *message, BOOL pin, void (^done)(NSString *text)) {
    presenter = ytt_top(presenter);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.secureTextEntry = pin;
        field.keyboardType = pin ? UIKeyboardTypeNumberPad : UIKeyboardTypeASCIICapable;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    __weak UIAlertController *weak = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"отмена" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) { done(nil); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"ок" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { done(weak.textFields.firstObject.text ?: @""); }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

static BOOL ytt_locked(void) { return !ytt_unlocked && [ytt_defaults stringForKey:ytt_pin_key].length; }

// закрываем все настройки youtube и окна мода (его настройки, sponsorblock, порядок вкладок),
// иначе мод и блок-лист можно выключить в обход пин-кода
static void ytt_gate_will_appear(UIViewController *vc) {
    if (ytt_locked()) vc.view.hidden = YES;
}

static void ytt_gate_did_appear(UIViewController *vc) {
    if (!ytt_locked()) { vc.view.hidden = NO; return; }
    if (vc.presentedViewController) return; // пин уже спрашивается
    __weak UIViewController *weak = vc;
    ytt_ask(vc, @"настройки заблокированы", @"введите пин-код", YES, ^(NSString *pin) {
        if (pin && [ytt_sha256(pin) isEqualToString:[ytt_defaults stringForKey:ytt_pin_key]]) {
            ytt_unlocked = YES;
            weak.view.hidden = NO;
            return;
        }
        if (pin) ytt_toast(@"неверный пин-код");
        UINavigationController *nav = weak.navigationController;
        if (nav.presentingViewController) [nav dismissViewControllerAnimated:YES completion:nil];
        else if (nav.viewControllers.count > 1) [nav popViewControllerAnimated:YES];
        else [weak dismissViewControllerAnimated:YES completion:nil];
    });
}

// настройки закрыты целиком — снова под пин (без этого пин спрашивался только после сворачивания приложения)
static void ytt_gate_did_disappear(UIViewController *vc) {
    UINavigationController *nav = vc.navigationController;
    if (vc.isBeingDismissed || nav.isBeingDismissed || (!nav && !vc.presentingViewController) || (nav && !nav.viewIfLoaded.window && !nav.presentingViewController))
        ytt_unlocked = NO;
}

// окна мода проверяются, только когда открыты первыми (а не вложены в уже открытые настройки)
static BOOL ytt_is_mod_root(UIViewController *vc) {
    UINavigationController *nav = vc.navigationController;
    if (nav) return nav.viewControllers.firstObject == vc;
    return vc.presentingViewController != nil;
}

%hook YTSettingsViewController
- (void)viewWillAppear:(BOOL)animated { %orig; ytt_gate_will_appear(self); }
- (void)viewDidAppear:(BOOL)animated { %orig; ytt_gate_did_appear(self); }
- (void)viewDidDisappear:(BOOL)animated { %orig; ytt_gate_did_disappear(self); }
%end

// классы мода подменяются вручную: у каждого свой оригинальный метод
static void ytt_lock_method(Class cls, SEL sel, void (*gate)(UIViewController *)) {
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return;
    void (*orig)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))method_getImplementation(method);
    IMP imp = imp_implementationWithBlock(^(UIViewController *vc, BOOL animated) {
        orig(vc, sel, animated);
        if (ytt_is_mod_root(vc)) gate(vc);
    });
    if (!class_addMethod(cls, sel, imp, method_getTypeEncoding(method))) method_setImplementation(method, imp);
}

static void ytt_lock_mod_pages(void) {
    for (NSString *name in @[@"YMSubSettingsViewController", @"YMSplitSettingsViewController", @"YMTabOrderViewController", @"YMOverlayButtonOrderViewController", @"SBSettingsViewController"]) {
        Class cls = NSClassFromString(name);
        if (!cls) { NSLog(@"[ytclean] нет класса %@, пин-код на него не повешен", name); continue; }
        ytt_lock_method(cls, @selector(viewWillAppear:), ytt_gate_will_appear);
        ytt_lock_method(cls, @selector(viewDidAppear:), ytt_gate_did_appear);
        ytt_lock_method(cls, @selector(viewDidDisappear:), ytt_gate_did_disappear);
    }
}

#pragma mark - раздел ytclean в mod

static void ytt_show_blocklist(UIViewController *settings) {
    NSArray *list = ytt_blocked();
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"заблокированные каналы" message:list.count ? @"нажмите на канал, чтобы разблокировать" : @"список пуст" preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *handle in list) {
        [sheet addAction:[UIAlertAction actionWithTitle:handle style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            ytt_set_blocked(handle, NO);
            ytt_toast([handle stringByAppendingString:@" разблокирован"]);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"добавить вручную" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        ytt_ask(settings, @"добавить канал", @"@handle из ссылки на канал", NO, ^(NSString *text) {
            NSString *handle = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
            if (!handle.length) return;
            ytt_set_blocked([handle hasPrefix:@"@"] ? handle : [@"@" stringByAppendingString:handle], YES);
            ytt_toast(@"канал заблокирован");
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"закрыть" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = settings.view; // ipad
    sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(settings.view.bounds), CGRectGetMidY(settings.view.bounds), 0, 0);
    [ytt_top(settings) presentViewController:sheet animated:YES completion:nil];
}

// при «убрать шортсы везде» включаем и все шортс-фильтры youmod: полка, история, подписки
static void ytt_sync_youmod_shorts(void) {
    if (![ytt_defaults boolForKey:ytt_no_shorts_key]) return;
    NSDictionary<NSString *, NSNumber *> *wanted = @{ @"YouModHideShortsShelf": @YES, @"YouModHideShortsHistory": @YES, @"YouModKeepShortsSubscript": @NO };
    [wanted enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSNumber *value, BOOL *stop) {
        if ([ytt_defaults boolForKey:key] != value.boolValue) [ytt_defaults setBool:value.boolValue forKey:key];
    }];
}

static NSString *const ytt_shorts_regular_key = @"ytt_shortsToRegular";

// окна для раздела ytclean в mod (кнопки раздела добавлены патчем youmod и шлют уведомления)
static void ytt_set_pin(UIViewController *page) {
    ytt_ask(page, @"новый пин-код", [NSString stringWithFormat:@"сейчас %@. минимум 4 цифры, пустое поле — выключить", [ytt_defaults stringForKey:ytt_pin_key].length ? @"вкл" : @"выкл"], YES, ^(NSString *pin) {
        if (!pin) return;
        if (pin.length && pin.length < 4) { ytt_toast(@"нужно минимум 4 цифры"); return; }
        if (pin.length) [ytt_defaults setObject:ytt_sha256(pin) forKey:ytt_pin_key];
        else [ytt_defaults removeObjectForKey:ytt_pin_key];
        ytt_unlocked = YES;
        ytt_toast(pin.length ? @"пин-код сохранён" : @"пин-код выключен");
    });
}

#pragma mark - шортсы как обычные видео

// команда открытия шортса (reelWatchEndpoint) подменяется на обычный watchEndpoint с тем же id
static YTICommand *ytt_regular(YTICommand *command) {
    if (![ytt_defaults boolForKey:ytt_shorts_regular_key] || ![command isKindOfClass:%c(YTICommand)]) return command;
    @try {
        if (![command respondsToSelector:@selector(hasReelWatchEndpoint)] || ![command hasReelWatchEndpoint]) return command;
        NSString *video_id = command.reelWatchEndpoint.videoId;
        if (video_id.length != 11 || ![%c(YTICommand) respondsToSelector:@selector(watchNavigationEndpointWithVideoID:)]) return command;
        return [%c(YTICommand) watchNavigationEndpointWithVideoID:video_id] ?: command;
    } @catch (NSException *e) {
        NSLog(@"[ytclean] шортс не подменён: %@", e);
        return command;
    }
}

%hook YTCommandResponderEvent
+ (instancetype)eventWithCommand:(YTICommand *)command entry:(id)entry sendClick:(BOOL)sendClick firstResponder:(id)firstResponder {
    return %orig(ytt_regular(command), entry, sendClick, firstResponder);
}
+ (instancetype)eventWithCommand:(YTICommand *)command fromView:(UIView *)view entry:(id)entry sendClick:(BOOL)sendClick firstResponder:(id)firstResponder {
    return %orig(ytt_regular(command), view, entry, sendClick, firstResponder);
}
+ (instancetype)eventWithCommand:(YTICommand *)command fromView:(UIView *)view displayTitle:(NSString *)displayTitle firstResponder:(id)firstResponder {
    return %orig(ytt_regular(command), view, displayTitle, firstResponder);
}
+ (instancetype)eventWithCommand:(YTICommand *)command fromView:(UIView *)view displayTitle:(NSString *)displayTitle entry:(id)entry externalClick:(BOOL)externalClick firstResponder:(id)firstResponder {
    return %orig(ytt_regular(command), view, displayTitle, entry, externalClick, firstResponder);
}
%end

// вкладка «шортс» в нижней панели убирается вместе с остальными шортсами
static void ytt_remove_shorts_tab(YTIPivotBarRenderer *renderer) {
    if (![ytt_defaults boolForKey:ytt_no_shorts_key] || ![renderer respondsToSelector:@selector(itemsArray)]) return;
    @try {
        NSMutableArray *items = [renderer itemsArray];
        NSIndexSet *shorts = [items indexesOfObjectsPassingTest:^BOOL(YTIPivotBarSupportedRenderers *item, NSUInteger idx, BOOL *stop) {
            NSString *pid = item.pivotBarItemRenderer.pivotIdentifier;
            if (!pid.length) pid = item.pivotBarIconOnlyItemRenderer.pivotIdentifier;
            return [pid isEqualToString:@"FEshorts"];
        }];
        if (shorts.count && shorts.count < items.count) [items removeObjectsAtIndexes:shorts];
    } @catch (NSException *e) {
        NSLog(@"[ytclean] вкладка шортс не убрана: %@", e);
    }
}

%hook YTPivotBarView
- (void)setRenderer:(YTIPivotBarRenderer *)renderer {
    ytt_remove_shorts_tab(renderer);
    %orig(renderer);
}
%end

%hook YTFloatingPivotBarView
- (void)setRenderer:(YTIPivotBarRenderer *)renderer {
    ytt_remove_shorts_tab(renderer);
    %orig(renderer);
}
%end

#pragma mark - ссылки youtube

// переподписанному youtube ios не отдаёт universal links: ссылка youtube.com / m.youtube.com / youtu.be,
// которую приложение отдаёт системе, уходила в safari. переводим её на схему youtube:// — её приложение
// открывает само (так же делает safari-расширение «открыть в youtube» из сборки, Extension/content.js)
static NSURL *ytt_app_url(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString, *host = url.host.lowercaseString;
    if (!([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) return nil;
    if (![@[@"youtube.com", @"www.youtube.com", @"m.youtube.com", @"youtu.be"] containsObject:host ?: @""]) return nil;
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSArray<NSString *> *parts = [[components.path ?: @"" componentsSeparatedByString:@"/"] filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
    NSString *first = parts.firstObject ?: @"", *second = parts.count > 1 ? parts[1] : @"";
    NSString *(^param)(NSString *) = ^NSString *(NSString *name) {
        for (NSURLQueryItem *item in components.queryItems) if ([item.name isEqualToString:name]) return item.value;
        return nil;
    };

    static NSRegularExpression *id_re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ id_re = [NSRegularExpression regularExpressionWithPattern:@"^[A-Za-z0-9_-]+$" options:0 error:nil]; });
    BOOL (^plain)(NSString *) = ^BOOL(NSString *text) { return text.length && [id_re firstMatchInString:text options:0 range:NSMakeRange(0, text.length)]; };

    NSString *video = nil;
    if ([host isEqualToString:@"youtu.be"]) video = first;
    else if ([first isEqualToString:@"watch"]) video = param(@"v");
    else if ([@[@"shorts", @"live", @"embed", @"v"] containsObject:first]) video = second;
    else if ([first isEqualToString:@"playlist"]) {
        NSString *list = param(@"list");
        return plain(list) ? [NSURL URLWithString:[@"youtube://playlist?list=" stringByAppendingString:list]] : nil;
    } else if ([first hasPrefix:@"@"]) return [NSURL URLWithString:[@"youtube://" stringByAppendingString:first]];
    else if ([@[@"channel", @"c", @"user"] containsObject:first] && second.length) return [NSURL URLWithString:[NSString stringWithFormat:@"youtube://%@/%@", first, second]];
    else return nil;

    if (video.length != 11 || !plain(video)) return nil;
    // t=, list=, index= остаются, метки «поделиться» и сам id видео — нет
    NSMutableArray<NSURLQueryItem *> *rest = [NSMutableArray array];
    for (NSURLQueryItem *item in components.percentEncodedQueryItems)
        if (![@[@"si", @"pp", @"feature", @"app", @"v"] containsObject:item.name]) [rest addObject:item];
    NSURLComponents *query = [NSURLComponents new];
    query.percentEncodedQueryItems = rest;
    NSString *tail = rest.count ? [@"&" stringByAppendingString:query.percentEncodedQuery] : @"";
    return [NSURL URLWithString:[NSString stringWithFormat:@"youtube://watch?v=%@%@", video, tail]];
}

%hook UIApplication
- (void)openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenExternalURLOptionsKey, id> *)options completionHandler:(void (^)(BOOL success))completion {
    NSURL *app_url = nil;
    @try { app_url = ytt_app_url(url); } @catch (NSException *e) { NSLog(@"[ytclean] ссылка не разобрана: %@", e); }
    // защита от петли: если youtube сам превращает youtube:// обратно в https, второй раз не подменяем
    static NSString *last;
    static CFAbsoluteTime last_time;
    if (app_url && [last isEqualToString:url.absoluteString] && CFAbsoluteTimeGetCurrent() - last_time < 3) app_url = nil;
    if (!app_url) { %orig; return; }
    last = url.absoluteString;
    last_time = CFAbsoluteTimeGetCurrent();
    NSMutableDictionary *opts = [options mutableCopy] ?: [NSMutableDictionary dictionary];
    [opts removeObjectForKey:UIApplicationOpenURLOptionUniversalLinksOnly];
    %orig(app_url, opts, completion);
}
%end

%ctor {
    [ytt_defaults registerDefaults:@{ ytt_no_shorts_key: @YES, ytt_shorts_regular_key: @YES }];
    // один раз включаем нужное в youmod: без рекламы, фоновое воспроизведение, без полки шортс
    if (![ytt_defaults boolForKey:@"ytt_youmodDefaultsSet"]) {
        for (NSString *key in @[@"YouModRemoveAds", @"YouModEnablesBackgroundPlayback", @"YouModHideShortsShelf"]) [ytt_defaults setBool:YES forKey:key];
        [ytt_defaults setBool:YES forKey:@"ytt_youmodDefaultsSet"];
    }
    [ytt_defaults setBool:NO forKey:@"YouModNotifyUpdates"]; // не предлагать обновиться на оригинальный youmod
    ytt_sync_youmod_shorts();
    ytt_handles = [NSMutableDictionary dictionaryWithContentsOfFile:ytt_cache_path()] ?: [NSMutableDictionary dictionary];
    if (ytt_handles.count > 20000) [ytt_handles removeAllObjects];
    ytt_pending = [NSMutableSet set];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        ytt_unlocked = NO;
        @synchronized (ytt_handles) { [ytt_handles writeToFile:ytt_cache_path() atomically:YES]; }
    }];
    // уведомления шлёт патч youmod из своих окон (главный поток), обрабатываем сразу, без очереди.
    // NSUserDefaultsDidChangeNotification с очередью main не использовать: поток, который пишет настройки,
    // ждёт главный поток — после входа в аккаунт youtube пишет их из фона, и запуск зависал намертво
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserverForName:@"ytclean.blocklist" object:nil queue:nil usingBlock:^(NSNotification *note) {
        if ([note.object isKindOfClass:UIViewController.class]) ytt_show_blocklist(note.object);
    }];
    [center addObserverForName:@"ytclean.pin" object:nil queue:nil usingBlock:^(NSNotification *note) {
        if ([note.object isKindOfClass:UIViewController.class]) ytt_set_pin(note.object);
    }];
    // «убрать шортсы везде» включили в mod — подтягиваем шортс-фильтры youmod
    [center addObserverForName:@"ytclean.shorts" object:nil queue:nil usingBlock:^(NSNotification *note) {
        dispatch_async(dispatch_get_main_queue(), ^{ ytt_sync_youmod_shorts(); });
    }];
    %init;
    // мод может загрузиться после нас — классы его окон ищем, когда все библиотеки уже загружены.
    // метку шортса тоже узнаём тут: в %ctor youtube ещё не инициализирован, трогать его protobuf рано
    dispatch_async(dispatch_get_main_queue(), ^{
        ytt_lock_mod_pages();
        ytt_init_reel_tag();
    });
}
