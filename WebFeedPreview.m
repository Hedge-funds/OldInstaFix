#import "WebFeedPreview.h"
#import "WebFeedParser.h"
#import "WebFeedTransport.h"

#include <ImageIO/ImageIO.h>
#include <objc/runtime.h>
#include <substrate.h>

static NSString *Text(id value) {
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

static NSURL *ImageURL(NSDictionary *media) {
    id versions = media[@"image_versions2"];
    id available = [versions isKindOfClass:[NSDictionary class]] ? versions[@"candidates"] : nil;
    if (![available isKindOfClass:[NSArray class]]) return nil;
    NSURL *best = nil;
    NSUInteger bestRank = NSUIntegerMax;
    for (id candidate in (NSArray *)available) {
        if (![candidate isKindOfClass:[NSDictionary class]]) continue;
        NSURL *url = [NSURL URLWithString:Text(candidate[@"url"])];
        NSString *host = [url.host lowercaseString];
        if (![url.scheme isEqualToString:@"https"] ||
            (![host hasSuffix:@".cdninstagram.com"] && ![host hasSuffix:@".fbcdn.net"])) continue;
        id rawWidth = candidate[@"width"];
        NSUInteger width = [rawWidth isKindOfClass:[NSNumber class]] ? [rawWidth unsignedIntegerValue] : 0;
        NSUInteger rank = width >= 400 ? width - 400 : 800 - width;
        if (rank < bestRank) { best = url; bestRank = rank; }
    }
    return best;
}

static UIImage *Thumbnail(NSData *data) {
    if (data.length == 0 || data.length > 4 * 1024 * 1024) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return nil;
    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @640,
    };
    CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    UIImage *result = image ? [UIImage imageWithCGImage:image] : nil;
    if (image) CGImageRelease(image);
    CFRelease(source);
    return result;
}

@interface OIFWebFeedCell : UITableViewCell
@property(nonatomic, strong) UILabel *author;
@property(nonatomic, strong) UILabel *caption;
@property(nonatomic, strong) UIImageView *photo;
@property(nonatomic, strong) NSURL *photoURL;
@property(nonatomic, strong) NSURLSessionDataTask *imageTask;
@end

@implementation OIFWebFeedCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier {
    self = [super initWithStyle:style reuseIdentifier:identifier];
    if (!self) return nil;
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    _author = [UILabel new];
    _author.font = [UIFont boldSystemFontOfSize:16];
    _caption = [UILabel new];
    _caption.font = [UIFont systemFontOfSize:14];
    _caption.numberOfLines = 2;
    _photo = [UIImageView new];
    _photo.contentMode = UIViewContentModeScaleAspectFit;
    _photo.backgroundColor = [UIColor colorWithWhite:0.96 alpha:1];
    [self.contentView addSubview:_author];
    [self.contentView addSubview:_photo];
    [self.contentView addSubview:_caption];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = MAX(0, CGRectGetWidth(self.contentView.bounds) - 32);
    self.author.frame = CGRectMake(16, 8, width, 22);
    self.photo.frame = CGRectMake(16, 36, width, 172);
    self.caption.frame = CGRectMake(16, 214, width, 40);
}

- (void)prepareForReuse {
    [super prepareForReuse];
    [self.imageTask cancel];
    self.imageTask = nil;
    self.photoURL = nil;
    self.photo.image = nil;
}
@end

@interface OIFWebFeedPreviewController : UITableViewController
@property(nonatomic, copy) NSArray<NSDictionary *> *posts;
@property(nonatomic, strong) NSCache *images;
@property(nonatomic, strong) NSURLSession *imageSession;
@property(nonatomic) BOOL loading;
@end

@implementation OIFWebFeedPreviewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Веб-лента";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(closePreview)];
    self.tableView.rowHeight = 262;
    [self.tableView registerClass:[OIFWebFeedCell class] forCellReuseIdentifier:@"Post"];
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(loadPosts) forControlEvents:UIControlEventValueChanged];
    self.images = [NSCache new];
    self.images.totalCostLimit = 8 * 1024 * 1024;
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    config.HTTPCookieStorage = nil;
    config.HTTPShouldSetCookies = NO;
    config.timeoutIntervalForRequest = 8;
    config.timeoutIntervalForResource = 12;
    config.HTTPMaximumConnectionsPerHost = 2;
    self.imageSession = [NSURLSession sessionWithConfiguration:config];
    [self loadPosts];
}

- (void)dealloc {
    [self.imageSession invalidateAndCancel];
}

- (void)closePreview {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)displayNote:(NSString *)text {
    if (!text.length) { self.tableView.backgroundView = nil; return; }
    UILabel *label = [UILabel new];
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentCenter;
    label.textColor = [UIColor darkGrayColor];
    label.font = [UIFont systemFontOfSize:15];
    label.text = text;
    self.tableView.backgroundView = label;
}

- (void)loadPosts {
    if (self.loading) return;
    self.loading = YES;
    if (!self.posts.count) [self displayNote:@"Загружаю ленту…"];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            NSError *error = nil;
            NSData *html = OIFDownloadWebFeedHome(&error);
            NSArray *items = html ? OIFWebFeedItemsFromHTML(html, NULL) : nil;
            NSMutableArray *media = [NSMutableArray arrayWithCapacity:items.count];
            for (NSDictionary *item in items) [media addObject:item[@"media_or_ad"]];
            dispatch_async(dispatch_get_main_queue(), ^{
                OIFWebFeedPreviewController *preview = weakSelf;
                if (!preview) return;
                preview.loading = NO;
                [preview.refreshControl endRefreshing];
                if (media.count) {
                    preview.posts = media;
                    [preview displayNote:nil];
                    [preview.tableView reloadData];
                } else if (!preview.posts.count) {
                    NSString *message = error.localizedDescription ?: @"Instagram не передал посты в веб-ленте.";
                    [preview displayNote:[message stringByAppendingString:@"\nПотяни вниз, чтобы повторить."]];
                }
            });
        }
    });
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.posts.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    OIFWebFeedCell *cell = [tableView dequeueReusableCellWithIdentifier:@"Post" forIndexPath:indexPath];
    NSDictionary *media = self.posts[indexPath.row];
    id user = media[@"user"] ?: media[@"owner"];
    cell.author.text = [user isKindOfClass:[NSDictionary class]] ? Text(user[@"username"]) : @"";
    id caption = media[@"caption"];
    cell.caption.text = [caption isKindOfClass:[NSDictionary class]] ? Text(caption[@"text"]) : Text(caption);
    NSURL *url = ImageURL(media);
    cell.photoURL = url;
    if (!url) return cell;

    UIImage *cached = [self.images objectForKey:url];
    if (cached) { cell.photo.image = cached; return cell; }
    __weak OIFWebFeedCell *weakCell = cell;
    NSCache *cache = self.images;
    cell.imageTask = [self.imageSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || ![response isKindOfClass:[NSHTTPURLResponse class]] || ((NSHTTPURLResponse *)response).statusCode != 200) return;
        UIImage *image = Thumbnail(data);
        if (!image) return;
        [cache setObject:image forKey:url cost:(NSUInteger)(image.size.width * image.size.height * 4)];
        dispatch_async(dispatch_get_main_queue(), ^{
            OIFWebFeedCell *visibleCell = weakCell;
            if ([visibleCell.photoURL isEqual:url]) visibleCell.photo.image = image;
        });
    }];
    [cell.imageTask resume];
    return cell;
}
@end

void OIFPresentWebFeedPreview(UIViewController *host) {
    if (!host || host.presentedViewController || !host.isViewLoaded || !host.view.window) return;
    UITableViewController *preview = [[OIFWebFeedPreviewController alloc] initWithStyle:UITableViewStylePlain];
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:preview];
    navigation.modalPresentationStyle = UIModalPresentationFullScreen;
    [host presentViewController:navigation animated:YES completion:nil];
}

@interface OIFWebFeedButtonTarget : NSObject
@property(nonatomic, weak) UIViewController *host;
@end

@implementation OIFWebFeedButtonTarget
- (void)openPreview { OIFPresentWebFeedPreview(self.host); }
@end

static char webFeedButtonKey;
static void (*originalFeedDidAppear)(UIViewController *, SEL, BOOL);

static void FeedDidAppear(UIViewController *controller, SEL selector, BOOL animated) {
    originalFeedDidAppear(controller, selector, animated);
    if (YES) return;
    OIFWebFeedButtonTarget *target = [OIFWebFeedButtonTarget new];
    target.host = controller;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:@"Веб-лента" forState:UIControlStateNormal];
    [button addTarget:target action:@selector(openPreview) forControlEvents:UIControlEventTouchUpInside];
    button.backgroundColor = [UIColor colorWithWhite:0.96 alpha:1];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *view = controller.view;
    [view addSubview:button];
    [NSLayoutConstraint activateConstraints:@[
        [button.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-12],
        [button.bottomAnchor constraintEqualToAnchor:controller.bottomLayoutGuide.topAnchor constant:-10],
        [button.widthAnchor constraintEqualToConstant:110],
        [button.heightAnchor constraintEqualToConstant:38],
    ]];
    objc_setAssociatedObject(controller, &webFeedButtonKey, target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void OIFInstallWebFeedPreview(void) {
    Class home = objc_getClass("IGMainFeedViewController");
    SEL selector = @selector(viewDidAppear:);
    if (home && class_getInstanceMethod(home, selector)) {
        MSHookMessageEx(home, selector, (IMP)&FeedDidAppear, (IMP *)&originalFeedDidAppear);
    }
}
