// ytclean: дополнения поверх youmod (tonwalter888/youmod, gplv3).
// youmod даёт рекламу, фон, шортсы в ленте и прочее; здесь — блок-лист каналов, пин-код на настройки,
// шортсы везде (поиск, каналы, похожие, плейлисты, карусели, чип «Shorts») и открытие шортсов как обычных видео.
// фильтрация ленты и поиск @handle в данных сделаны по образцу youmod. весь текст интерфейса — на английском.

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
#import <YouTubeHeader/YTIPlaylistVideoListRenderer.h>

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

// поля protobuf, которых нет в заголовках
@interface GPBMessage (ytt)
- (BOOL)hasElementRenderer;
- (BOOL)hasPlaylistVideoRenderer;
- (BOOL)hasPlaylistVideoListRenderer;
- (id)playlistVideoListRenderer;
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
        NSLog(@"[ytclean] toast not shown: %@", e);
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
        NSLog(@"[ytclean] reelWatchEndpoint tag not found: %@", e);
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

// строка ровно «Shorts» (перед ней байт длины 6): заголовок плитки «shorts · n watched», чип и вкладка shorts.
// youtube не переводит это слово, в том числе в русском интерфейсе
static BOOL ytt_has_shorts_title(NSData *data) {
    static NSData *needle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ needle = [NSData dataWithBytes:"\x06Shorts" length:7]; });
    return data.length >= needle.length && [data rangeOfData:needle options:0 range:NSMakeRange(0, data.length)].location != NSNotFound;
}

// длительность до 3:00 строкой вида «2:08» (перед ней байт длины 4): такое видео может оказаться шортсом
static BOOL ytt_short_duration(NSData *data) {
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSUInteger n = data.length;
    for (NSUInteger i = 0; i + 4 < n; i++) {
        if (b[i] != 0x04 || b[i + 2] != ':') continue;
        uint8_t m = b[i + 1], s1 = b[i + 3], s2 = b[i + 4];
        if (m < '0' || m > '3' || s1 < '0' || s1 > '5' || s2 < '0' || s2 > '9') continue;
        if (m == '3' && (s1 != '0' || s2 != '0')) continue;
        return YES;
    }
    return NO;
}

static NSSet<NSString *> *ytt_video_ids(NSString *text) {
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ re = [NSRegularExpression regularExpressionWithPattern:@"i\\.ytimg\\.com/vi(?:_webp)?/([A-Za-z0-9_-]{11})/" options:0 error:nil]; });
    NSMutableSet *ids = [NSMutableSet set];
    for (NSTextCheckingResult *match in [re matchesInString:text options:0 range:NSMakeRange(0, text.length)])
        [ids addObject:[text substringWithRange:[match rangeAtIndex:1]]];
    return ids;
}

// id видео по превью; если видео несколько (плейлист, микс, карусель) или нет совсем — nil
static NSString *ytt_video_id(NSString *text) {
    NSSet *ids = ytt_video_ids(text);
    return ids.count == 1 ? ids.anyObject : nil;
}

// карточка плейлиста (понравившиеся, смотреть позже, свои плейлисты): её не трогаем, даже если превью — шортс
static BOOL ytt_is_playlist_card(NSString *text) {
    static NSRegularExpression *re;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ re = [NSRegularExpression regularExpressionWithPattern:@"(?:^|[^A-Za-z0-9_-])VL(?:LL|WL|LM|PL|OL|RD|FL|UU|SE)" options:0 error:nil]; });
    return [re firstMatchInString:text options:0 range:NSMakeRange(0, text.length)] != nil;
}

#pragma mark - проверка «шортс или нет» по ссылке youtube.com/shorts/id

// у шортса в плейлисте (понравившиеся и т.п.) и в обычной ленте может не быть ни одной метки. youtube сам
// отвечает: /shorts/id обычного видео перенаправляет на /watch, у шортса — открывается. спрашиваем только
// про видео до 3 минут, без куки аккаунта, ответ кэшируем навсегда
static NSMutableDictionary<NSString *, NSNumber *> *ytt_shorts_known; // id видео -> @YES шортс, @NO обычное
static NSMutableSet<NSString *> *ytt_probe_pending, *ytt_probe_failed;
static NSMutableDictionary<NSNumber *, NSNumber *> *ytt_probe_results;      // задача -> 1 шортс, 0 обычное
static NSMutableDictionary<NSNumber *, void (^)(int)> *ytt_probe_callbacks;

static NSNumber *ytt_known_short(NSString *video_id) {
    @synchronized (ytt_shorts_known) { return ytt_shorts_known[video_id]; }
}

static NSString *ytt_known_path(void) {
    return [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"ytt_shorts.plist"];
}

@interface ytt_probe_delegate : NSObject <NSURLSessionDataDelegate>
@end

@implementation ytt_probe_delegate
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completion {
    NSString *path = request.URL.path ?: @"", *host = request.URL.host.lowercaseString ?: @"";
    if ([path hasPrefix:@"/shorts/"] && [host hasSuffix:@"youtube.com"]) { completion(request); return; } // например, на m.youtube.com
    if ([path hasPrefix:@"/watch"]) @synchronized (ytt_probe_results) { ytt_probe_results[@(task.taskIdentifier)] = @0; }
    completion(nil); // /watch — обычное видео; страница согласия и прочее — ответа нет
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completion {
    NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
    if ([http isKindOfClass:NSHTTPURLResponse.class] && http.statusCode == 200 && [http.URL.path hasPrefix:@"/shorts/"])
        @synchronized (ytt_probe_results) { ytt_probe_results[@(task.taskIdentifier)] = @1; }
    completion(NSURLSessionResponseCancel); // саму страницу не качаем
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSNumber *key = @(task.taskIdentifier), *result;
    void (^callback)(int);
    @synchronized (ytt_probe_results) {
        result = ytt_probe_results[key];
        callback = ytt_probe_callbacks[key];
        [ytt_probe_results removeObjectForKey:key];
        [ytt_probe_callbacks removeObjectForKey:key];
    }
    if (callback) callback(result ? result.intValue : -1);
}
@end

static NSURLSession *ytt_probe_session(void) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.HTTPMaximumConnectionsPerHost = 4;
        config.HTTPShouldSetCookies = NO;
        config.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
        config.timeoutIntervalForRequest = 15;
        session = [NSURLSession sessionWithConfiguration:config delegate:[ytt_probe_delegate new] delegateQueue:nil];
    });
    return session;
}

static void ytt_probe_short(NSString *video_id, void (^done)(BOOL is_short)) {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[@"https://www.youtube.com/shorts/" stringByAppendingString:video_id]]];
    request.HTTPShouldHandleCookies = NO;
    [request setValue:@"SOCS=CAI" forHTTPHeaderField:@"Cookie"]; // без окна согласия на cookies (ес)
    [request setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionDataTask *task = [ytt_probe_session() dataTaskWithRequest:request];
    void (^callback)(int) = ^(int result) { // переменная блока — чтобы он скопировался с ним в словарь
        if (result >= 0) { @synchronized (ytt_shorts_known) { ytt_shorts_known[video_id] = @(result == 1); } }
        else { @synchronized (ytt_probe_failed) { [ytt_probe_failed addObject:video_id]; } } // в этот запуск больше не спрашиваем
        dispatch_async(dispatch_get_main_queue(), ^{ done(result == 1); });
    };
    @synchronized (ytt_probe_results) { ytt_probe_callbacks[@(task.taskIdentifier)] = callback; }
    [task resume];
}

#pragma mark - журнал для отладки (настройки mod → ytclean → export debug log)

static NSMutableArray *ytt_log_screens;  // последние списки, которые прошли через фильтр
static NSMutableArray *ytt_log_elements; // последние элементы с шортсами, чипами и т.п.

static void ytt_log_push(NSMutableArray *log, id entry, NSUInteger limit) {
    if (!log || !entry) return;
    @synchronized (log) {
        [log addObject:entry];
        while (log.count > limit) [log removeObjectAtIndex:0];
    }
}

#pragma mark - вырезание шортсов из каруселей и чипа «Shorts» (вкладка «вы», подписки, понравившиеся)

// карусель часто приходит одним элементом, внутри которого все карточки. разбираем protobuf,
// ищем повторяющееся поле, где записи — карточки разных видео, и выкидываем записи-шортсы.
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

static NSData *ytt_payload(NSData *data, const ytt_field *f) {
    return [data subdataWithRange:NSMakeRange(f->payload, f->payload_length)];
}

// данные без выкинутых записей и с заменёнными (длины записей пересчитываются)
static NSData *ytt_rebuild(NSData *data, NSData *parsed, NSIndexSet *drop, NSDictionary<NSNumber *, NSData *> *replaced) {
    const ytt_field *fields = (const ytt_field *)parsed.bytes;
    NSUInteger count = parsed.length / sizeof(ytt_field);
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSMutableData *result = [NSMutableData dataWithCapacity:data.length];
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

// запись карусели — шортс? одно видео: метки шортса или youtube уже ответил, что это шортс.
// несколько превью (плитка «shorts · n watched»): только явные признаки — команда шортса, ссылка /shorts/, заголовок «Shorts»
static BOOL ytt_card_is_short(NSData *entry, NSString *text, NSSet<NSString *> *ids) {
    if (ytt_is_playlist_card(text)) return NO;
    if (ids.count == 1) return ytt_data_is_short(entry, text) || ytt_has_shorts_title(entry) || ytt_known_short(ids.anyObject).boolValue;
    return ytt_has_reel_command(entry) || [text containsString:@"/shorts/"] || ytt_has_shorts_title(entry);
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
        NSMutableSet *all_ids = [NSMutableSet set];
        NSMutableIndexSet *shorts = [NSMutableIndexSet indexSet];
        __block NSUInteger cards = 0;
        [group enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
            if (fields[i].payload_length < 400) return; // превью, подписи и т.п. — не карточки
            NSData *entry = ytt_payload(data, &fields[i]);
            NSString *text = ytt_text(entry);
            NSSet *ids = ytt_video_ids(text);
            if (!ids.count) return; // не карточка видео («показать все» и т.п.) — оставляем
            cards++;
            [all_ids unionSet:ids];
            if (ytt_card_is_short(entry, text, ids)) [shorts addIndex:i];
        }];
        if (cards >= 2 && all_ids.count >= 2) [drop addIndexes:shorts]; // это список разных видео — убираем шортсы
    }

    NSMutableDictionary<NSNumber *, NSData *> *replaced = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < count; i++) {
        if (fields[i].wire != 2 || fields[i].payload_length < 4 || [drop containsIndex:i]) continue;
        NSData *entry = ytt_payload(data, &fields[i]);
        if (!ytt_data_is_short(entry, ytt_text(entry)) && !ytt_has_shorts_title(entry)) continue; // внутри нет шортсов — не спускаемся
        NSData *stripped = ytt_strip_shorts(entry, depth + 1);
        if (stripped) replaced[@(i)] = stripped;
    }
    if (!drop.count && !replaced.count) return nil;
    return ytt_rebuild(data, parsed, drop, replaced);
}

// «скелет» записи: номера полей и номера полей вложенных сообщений, без самих строк.
// у чипов «Videos» и «Shorts» он одинаковый, у разнородных соседей (шапка, ряд каналов, свойства) — нет
static NSString *ytt_signature(NSData *data, int depth) {
    NSData *parsed = ytt_fields(data);
    if (!parsed) return nil;
    const ytt_field *fields = (const ytt_field *)parsed.bytes;
    NSUInteger count = parsed.length / sizeof(ytt_field);
    NSMutableString *signature = [NSMutableString string];
    for (NSUInteger i = 0; i < count; i++) {
        [signature appendFormat:@"%llu.%d", (unsigned long long)fields[i].number, fields[i].wire];
        if (fields[i].wire == 2 && depth < 1 && fields[i].payload_length >= 2) {
            NSString *child = ytt_signature(ytt_payload(data, &fields[i]), depth + 1);
            if (child) [signature appendFormat:@"{%@}", child];
        }
        [signature appendString:@","];
    }
    return signature;
}

// выкидываем чип с текстом «Shorts» из полосы чипов. сначала ищем глубже: снаружи «Shorts» есть и у самой
// полосы, и у всего заголовка ленты. запись выкидывается, только если рядом есть такая же по устройству запись без «Shorts»
static NSData *ytt_strip_chips(NSData *data, int depth) {
    if (depth > 40 || data.length < 8) return nil;
    NSData *parsed = ytt_fields(data);
    if (!parsed) return nil;
    const ytt_field *fields = (const ytt_field *)parsed.bytes;
    NSUInteger count = parsed.length / sizeof(ytt_field);

    NSMutableIndexSet *titled = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < count; i++)
        if (fields[i].wire == 2 && fields[i].payload_length >= 7 && ytt_has_shorts_title(ytt_payload(data, &fields[i]))) [titled addIndex:i];
    if (!titled.count) return nil;

    NSMutableDictionary<NSNumber *, NSData *> *replaced = [NSMutableDictionary dictionary];
    NSMutableIndexSet *drop = [NSMutableIndexSet indexSet];
    [titled enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
        NSData *entry = ytt_payload(data, &fields[i]);
        NSData *stripped = ytt_strip_chips(entry, depth + 1);
        if (stripped) { replaced[@(i)] = stripped; return; }
        if (entry.length < 64) return; // слишком маленькая запись — это сама строка или свойство, а не чип
        NSString *signature = ytt_signature(entry, 0);
        if (!signature.length) return;
        for (NSUInteger j = 0; j < count; j++) {
            if (j == i || fields[j].number != fields[i].number || fields[j].wire != 2 || [titled containsIndex:j] || fields[j].payload_length < 64) continue;
            if ([ytt_signature(ytt_payload(data, &fields[j]), 0) isEqualToString:signature]) { [drop addIndex:i]; return; }
        }
    }];
    if (!drop.count && !replaced.count) return nil;
    return ytt_rebuild(data, parsed, drop, replaced);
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
    BOOL interesting = NO;
    @try {
        NSString *text = ytt_text(data);
        BOOL titled = ytt_has_shorts_title(data);
        // сначала дешёвый поиск меток шортса, регулярка по id видео — только если они есть
        if ((titled || ytt_data_is_short(data, text)) && !ytt_video_id(text)) {
            interesting = YES;
            result = ytt_strip_shorts(data, 0) ?: data;
        }
        // полоса чипов (подписки, понравившиеся, история, поиск): убираем чип «Shorts»
        if (titled && ytt_has_shorts_title(result) && [text rangeOfString:@"chip" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            interesting = YES;
            result = ytt_strip_chips(result, 0) ?: result;
        }
    } @catch (NSException *e) {
        NSLog(@"[ytclean] element not processed: %@", e);
    }
    if (interesting) ytt_log_push(ytt_log_elements, @[data, result], 40);
    objc_setAssociatedObject(self, ytt_stripped_key, @[data, result], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return result;
}
%end

#pragma mark - фильтр ленты, поиска, каналов, похожих видео, плейлистов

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

// отдельная плитка «shorts · n watched» (несколько превью, заголовок «Shorts», признаки шортса).
// карусель, из которой шортсы вырезать не вышло, сюда не попадает: в ней больше видео
static BOOL ytt_is_shorts_tile(YTIElementRenderer *renderer) {
    NSData *element = renderer.elementData; // уже после вырезания шортсов
    if (![element isKindOfClass:NSData.class] || !ytt_has_shorts_title(element)) return NO;
    NSString *text = ytt_text(element);
    if (!ytt_has_reel_command(element) && ![text containsString:@"/shorts/"] && ![text containsString:@"/oar"]) return NO;
    NSUInteger ids = ytt_video_ids(text).count;
    return ids >= 1 && ids <= 4;
}

// строка плейлиста без elementRenderer (YTIPlaylistVideoRenderer): шортс, если открывается как шортс
static BOOL ytt_native_is_short(id item) {
    id renderer = [item respondsToSelector:@selector(playlistVideoRenderer)] ? [item playlistVideoRenderer] : item;
    if (![renderer respondsToSelector:@selector(navigationEndpoint)]) return NO;
    YTICommand *command = [renderer navigationEndpoint];
    if (![command isKindOfClass:%c(YTICommand)]) return NO;
    if ([command respondsToSelector:@selector(hasReelWatchEndpoint)] && [command hasReelWatchEndpoint]) return YES;
    return [[command description] containsString:@"WEB_PAGE_TYPE_SHORTS"];
}

static BOOL ytt_should_hide(id item, NSSet *blocked, NSMutableSet *unknown_handles, NSMutableSet *unknown_shorts) {
    if (![item isKindOfClass:%c(GPBMessage)]) return NO;
    BOOL no_shorts = [ytt_defaults boolForKey:ytt_no_shorts_key];
    // незаданное поле protobuf возвращает пустое сообщение, а не nil — смотрим has*
    YTIElementRenderer *renderer = nil;
    if ([item respondsToSelector:@selector(elementRenderer)] && (![item respondsToSelector:@selector(hasElementRenderer)] || [item hasElementRenderer])) renderer = [item elementRenderer];
    if (![renderer isKindOfClass:%c(YTIElementRenderer)]) renderer = nil;
    BOOL playlist_row = !renderer && ([item respondsToSelector:@selector(hasPlaylistVideoRenderer)] ? [item hasPlaylistVideoRenderer] : [item respondsToSelector:@selector(navigationEndpoint)]);
    BOOL card = renderer || playlist_row;
    // не карточка и не строка плейлиста (например, полка reel) — проверяем только на шортсы
    if (!card && !no_shorts) return NO;
    NSData *data = renderer ? [renderer data] : [(GPBMessage *)item data];
    NSString *text = ytt_text(data);
    NSString *video_id = ytt_video_id(text);
    if (no_shorts) {
        if (ytt_is_shorts(renderer ?: item, data, text)) return YES;
        if (renderer && !video_id && ytt_is_shorts_tile(renderer)) return YES;
        if (playlist_row && ytt_native_is_short(item)) return YES;
        if (card && video_id) {
            NSNumber *known = ytt_known_short(video_id);
            if (known.boolValue) return YES;
            if (!known && ytt_short_duration(data)) [unknown_shorts addObject:video_id];
        }
    }
    if (!card || !blocked.count || !video_id) return NO;
    NSSet *handles = ytt_handles_in(data);
    if (handles.count) return [handles intersectsSet:blocked];
    NSString *handle = ytt_cached_handle(video_id);
    if (!handle) [unknown_handles addObject:video_id];
    return handle.length && [blocked containsObject:handle];
}

// элементы секции: обычная секция, полка-карусель или список видео плейлиста
static NSMutableArray *ytt_section_items(id section) {
    if ([section isKindOfClass:%c(YTIItemSectionRenderer)]) return ((YTIItemSectionRenderer *)section).contentsArray;
    if ([section isKindOfClass:%c(YTIShelfRenderer)]) return ((YTIShelfRenderer *)section).content.horizontalListRenderer.itemsArray;
    Class playlist = NSClassFromString(@"YTIPlaylistVideoListRenderer");
    if (playlist && [section isKindOfClass:playlist]) return ((YTIPlaylistVideoListRenderer *)section).contentsArray;
    return nil;
}

// список видео плейлиста, вложенный в элемент секции
static NSMutableArray *ytt_nested_items(id item) {
    if (![item respondsToSelector:@selector(hasPlaylistVideoListRenderer)] || ![item hasPlaylistVideoListRenderer]) return nil;
    id list = [item playlistVideoListRenderer];
    return [list respondsToSelector:@selector(contentsArray)] ? [list contentsArray] : nil;
}

static void ytt_filter_items(NSMutableArray *items, NSSet *blocked, NSMutableSet *unknown_handles, NSMutableSet *unknown_shorts) {
    if (![items isKindOfClass:NSMutableArray.class] || !items.count) return;
    [items removeObjectsAtIndexes:[items indexesOfObjectsPassingTest:^BOOL(id item, NSUInteger i, BOOL *s) {
        NSMutableArray *nested = ytt_nested_items(item);
        if (nested) { ytt_filter_items(nested, blocked, unknown_handles, unknown_shorts); return nested.count == 0; }
        return ytt_should_hide(item, blocked, unknown_handles, unknown_shorts);
    }]];
}

static NSArray *ytt_filter(YTInnerTubeCollectionViewController *controller, NSArray *sections) {
    NSSet *blocked = [NSSet setWithArray:ytt_blocked()];
    if (!sections.count || (!blocked.count && ![ytt_defaults boolForKey:ytt_no_shorts_key])) return sections;
    NSMutableSet *unknown_handles = [NSMutableSet set], *unknown_shorts = [NSMutableSet set];

    // для журнала отладки: что пришло до фильтра
    NSMutableArray *snapshot = [NSMutableArray array];
    for (id section in sections) {
        NSArray *items = ytt_section_items(section);
        [snapshot addObject:@[section, items ? [items copy] : @[]]];
    }
    ytt_log_push(ytt_log_screens, @[NSStringFromClass(object_getClass(controller)), snapshot], 8);

    NSMutableArray *result = [sections mutableCopy];
    [result removeObjectsAtIndexes:[result indexesOfObjectsPassingTest:^BOOL(id section, NSUInteger idx, BOOL *stop) {
        NSMutableArray *items = ytt_section_items(section);
        if (!items.count) return NO;
        ytt_filter_items(items, blocked, unknown_handles, unknown_shorts);
        return items.count == 0;
    }]];

    // у части карточек нет @handle — узнаём канал по id видео; короткие видео без меток проверяем по ссылке /shorts/.
    // нашёлся заблокированный канал или шортс — перерисовываем
    @synchronized (ytt_pending) { [unknown_handles minusSet:ytt_pending]; [ytt_pending unionSet:unknown_handles]; }
    @synchronized (ytt_probe_failed) { [unknown_shorts minusSet:ytt_probe_failed]; }
    @synchronized (ytt_probe_pending) { [unknown_shorts minusSet:ytt_probe_pending]; [ytt_probe_pending unionSet:unknown_shorts]; }
    if (unknown_handles.count || unknown_shorts.count) {
        __weak YTInnerTubeCollectionViewController *weak = controller;
        dispatch_group_t group = dispatch_group_create();
        __block BOOL found = NO;
        for (NSString *video_id in unknown_handles) {
            dispatch_group_enter(group);
            ytt_fetch_handle(video_id, ^(NSString *handle) {
                @synchronized (ytt_pending) { [ytt_pending removeObject:video_id]; }
                if (handle && [blocked containsObject:handle]) found = YES;
                dispatch_group_leave(group);
            });
        }
        for (NSString *video_id in unknown_shorts) {
            dispatch_group_enter(group);
            ytt_probe_short(video_id, ^(BOOL is_short) {
                @synchronized (ytt_probe_pending) { [ytt_probe_pending removeObject:video_id]; }
                if (is_short) found = YES;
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
    @catch (NSException *e) { NSLog(@"[ytclean] filter skipped: %@", e); return sections; }
}

%hook YTInnerTubeCollectionViewController
- (void)displaySectionsWithReloadingSectionControllerByRenderer:(id)renderer {
    if (class_getInstanceVariable(object_getClass(self), "_sectionRenderers")) {
        @try {
            NSArray *sections = [self valueForKey:@"_sectionRenderers"];
            NSArray *filtered = ytt_safe_filter(self, sections);
            if (filtered != sections) [self setValue:filtered forKey:@"_sectionRenderers"];
        } @catch (NSException *e) { NSLog(@"[ytclean] _sectionRenderers unavailable: %@", e); }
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
    [actions addObject:[%c(YTActionSheetAction) actionWithTitle:@"block channel" iconImage:icon style:0 handler:^(YTActionSheetAction *action) {
        ytt_fetch_handle(video_id, ^(NSString *handle) {
            if (!handle) { ytt_toast(@"couldn't find the channel"); return; }
            ytt_set_blocked(handle, YES);
            ytt_toast([NSString stringWithFormat:@"%@ blocked, refresh the feed", handle]);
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
        ytt_toast([NSString stringWithFormat:@"%@ is blocked", handle]);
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
    [alert addAction:[UIAlertAction actionWithTitle:@"cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) { done(nil); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"ok" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { done(weak.textFields.firstObject.text ?: @""); }]];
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
    ytt_ask(vc, @"settings are locked", @"enter your pin", YES, ^(NSString *pin) {
        if (pin && [ytt_sha256(pin) isEqualToString:[ytt_defaults stringForKey:ytt_pin_key]]) {
            ytt_unlocked = YES;
            weak.view.hidden = NO;
            return;
        }
        if (pin) ytt_toast(@"wrong pin");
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
        if (!cls) { NSLog(@"[ytclean] no class %@, pin lock skipped", name); continue; }
        ytt_lock_method(cls, @selector(viewWillAppear:), ytt_gate_will_appear);
        ytt_lock_method(cls, @selector(viewDidAppear:), ytt_gate_did_appear);
        ytt_lock_method(cls, @selector(viewDidDisappear:), ytt_gate_did_disappear);
    }
}

#pragma mark - раздел ytclean в mod

static void ytt_show_blocklist(UIViewController *settings) {
    NSArray *list = ytt_blocked();
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"blocked channels" message:list.count ? @"tap a channel to unblock it" : @"the list is empty" preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *handle in list) {
        [sheet addAction:[UIAlertAction actionWithTitle:handle style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            ytt_set_blocked(handle, NO);
            ytt_toast([handle stringByAppendingString:@" unblocked"]);
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"add manually" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        ytt_ask(settings, @"add channel", @"@handle from the channel link", NO, ^(NSString *text) {
            NSString *handle = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
            if (!handle.length) return;
            ytt_set_blocked([handle hasPrefix:@"@"] ? handle : [@"@" stringByAppendingString:handle], YES);
            ytt_toast(@"channel blocked");
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"close" style:UIAlertActionStyleCancel handler:nil]];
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
    ytt_ask(page, @"new pin", [NSString stringWithFormat:@"currently %@. at least 4 digits, leave empty to turn off", [ytt_defaults stringForKey:ytt_pin_key].length ? @"on" : @"off"], YES, ^(NSString *pin) {
        if (!pin) return;
        if (pin.length && pin.length < 4) { ytt_toast(@"at least 4 digits"); return; }
        if (pin.length) [ytt_defaults setObject:ytt_sha256(pin) forKey:ytt_pin_key];
        else [ytt_defaults removeObjectForKey:ytt_pin_key];
        ytt_unlocked = YES;
        ytt_toast(pin.length ? @"pin saved" : @"pin turned off");
    });
}

// журнал для отладки: что пришло в последние списки и элементы с шортсами или чипами (данные — base64 protobuf).
// файл отправляется через «поделиться», если шортсы где-то остались
static NSString *ytt_base64(NSData *data, NSUInteger limit) {
    if (data.length > limit) data = [data subdataWithRange:NSMakeRange(0, limit)];
    return [data base64EncodedStringWithOptions:0];
}

static void ytt_export_debug(UIViewController *page) {
    NSMutableString *out = [NSMutableString string];
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    [out appendFormat:@"ytclean debug log\nyoutube %@ (%@), ios %@\n", info[@"CFBundleShortVersionString"], info[@"CFBundleVersion"], UIDevice.currentDevice.systemVersion];
    [out appendFormat:@"ytt_noShorts %d, ytt_shortsToRegular %d, reel tag %@\n", [ytt_defaults boolForKey:ytt_no_shorts_key], [ytt_defaults boolForKey:ytt_shorts_regular_key], (id)ytt_reel_tag ?: @"none"];
    for (NSString *key in @[@"YouModHideShortsShelf", @"YouModHideShortsHistory", @"YouModKeepShortsSubscript"])
        [out appendFormat:@"%@ %d\n", key, [ytt_defaults boolForKey:key]];
    NSUInteger shorts = 0, regular = 0, failed = 0;
    @synchronized (ytt_shorts_known) {
        for (NSNumber *value in ytt_shorts_known.allValues) {
            if (value.boolValue) shorts++;
            else regular++;
        }
    }
    @synchronized (ytt_probe_failed) { failed = ytt_probe_failed.count; }
    [out appendFormat:@"probed: %lu shorts, %lu regular, %lu failed\n\n", (unsigned long)shorts, (unsigned long)regular, (unsigned long)failed];

    NSArray *screens, *elements;
    @synchronized (ytt_log_screens) { screens = [ytt_log_screens copy]; }
    @synchronized (ytt_log_elements) { elements = [ytt_log_elements copy]; }
    for (NSArray *screen in screens) {
        [out appendFormat:@"=== screen %@ ===\n", screen.firstObject];
        for (NSArray *section in screen.lastObject) {
            id renderer = section.firstObject;
            NSArray *items = section.lastObject, *current = ytt_section_items(renderer);
            [out appendFormat:@"--- section %@, %lu items\n", NSStringFromClass([renderer class]), (unsigned long)items.count];
            if (!items.count && [renderer isKindOfClass:%c(GPBMessage)]) [out appendFormat:@"%@\n", ytt_base64([(GPBMessage *)renderer data], 16384)];
            for (id item in items) {
                if (![item isKindOfClass:%c(GPBMessage)]) { [out appendFormat:@"[%@]\n", NSStringFromClass([item class])]; continue; }
                NSData *data = [(GPBMessage *)item data];
                NSString *text = ytt_text(data);
                NSSet *ids = ytt_video_ids(text);
                BOOL element = [item respondsToSelector:@selector(hasElementRenderer)] && [item hasElementRenderer];
                [out appendFormat:@"[%@] %@ element=%d ids=%lu marks=%d title=%d duration=%d known=%@\n", NSStringFromClass([item class]),
                    [current indexOfObjectIdenticalTo:item] != NSNotFound ? @"kept" : @"removed", element, (unsigned long)ids.count,
                    ytt_data_is_short(data, text), ytt_has_shorts_title(data), ytt_short_duration(data), ids.count == 1 ? (id)ytt_known_short(ids.anyObject) : (id)@"-"];
                if (!element) {
                    NSString *description = [item description];
                    [out appendFormat:@"%@\n", description.length > 4000 ? [description substringToIndex:4000] : description];
                }
                [out appendFormat:@"%@\n", ytt_base64(data, 32768)];
            }
        }
    }
    for (NSArray *entry in elements) {
        NSData *data = entry.firstObject, *result = entry.lastObject;
        [out appendFormat:@"=== element %lu bytes, %@ ===\n%@\n", (unsigned long)data.length,
            result == data ? @"unchanged" : [NSString stringWithFormat:@"stripped to %lu bytes", (unsigned long)result.length], ytt_base64(data, 131072)];
    }

    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"ytclean-debug.txt"]];
    if (![out writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:nil]) { ytt_toast(@"couldn't save the log"); return; }
    UIViewController *top = ytt_top(page);
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
    share.popoverPresentationController.sourceView = top.view; // ipad
    share.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds), CGRectGetMidY(top.view.bounds), 0, 0);
    [top presentViewController:share animated:YES completion:nil];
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
        NSLog(@"[ytclean] short not replaced: %@", e);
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
        NSLog(@"[ytclean] shorts tab not removed: %@", e);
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
    @try { app_url = ytt_app_url(url); } @catch (NSException *e) { NSLog(@"[ytclean] link not parsed: %@", e); }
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
    ytt_shorts_known = [NSMutableDictionary dictionaryWithContentsOfFile:ytt_known_path()] ?: [NSMutableDictionary dictionary];
    if (ytt_shorts_known.count > 50000) [ytt_shorts_known removeAllObjects];
    ytt_probe_pending = [NSMutableSet set];
    ytt_probe_failed = [NSMutableSet set];
    ytt_probe_results = [NSMutableDictionary dictionary];
    ytt_probe_callbacks = [NSMutableDictionary dictionary];
    ytt_log_screens = [NSMutableArray array];
    ytt_log_elements = [NSMutableArray array];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        ytt_unlocked = NO;
        @synchronized (ytt_handles) { [ytt_handles writeToFile:ytt_cache_path() atomically:YES]; }
        @synchronized (ytt_shorts_known) { [ytt_shorts_known writeToFile:ytt_known_path() atomically:YES]; }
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
    [center addObserverForName:@"ytclean.debug" object:nil queue:nil usingBlock:^(NSNotification *note) {
        if ([note.object isKindOfClass:UIViewController.class]) ytt_export_debug(note.object);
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
