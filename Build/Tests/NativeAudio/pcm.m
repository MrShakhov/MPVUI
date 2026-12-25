#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>

#define MP_TIME_MS_TO_NS(x) ((int64_t)(x) * 1000000LL)
#define MPMAX(a, b) ((a) > (b) ? (a) : (b))
#define MPMIN(a, b) ((a) < (b) ? (a) : (b))
#define MPCLAMP(x, low, high) MPMIN(MPMAX(x, low), high)
#define MP_VERBOSE(ao, ...) ((void)snprintf(NULL, 0, __VA_ARGS__))
#define MP_FATAL(...) ((void)0)
#define CONTROL_TRUE 1
#define CONTROL_FALSE 0
#include "ao_avfoundation_start.h"

// Exercise the production mobile and desktop branches on the host. Only the
// platform clock, renderer readiness, timer delivery, and source are simulated.
#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE TEST_MOBILE
#undef TARGET_OS_OSX
#define TARGET_OS_OSX (!TEST_MOBILE)
static char avfoundation_queue_key;
static int64_t now;
static int64_t mp_time_ns(void) { return now; }

@interface TestPCMSession : NSObject
@property double outputLatency;
+ (instancetype)sharedInstance;
@end
@implementation TestPCMSession
+ (instancetype)sharedInstance {
    static TestPCMSession *session;
    if (!session)
        session = [TestPCMSession new];
    return session;
}
@end
#define AVAudioSession TestPCMSession

@interface TestPCMSynchronizer : NSObject
@property CMTime observedTime;
@property(nonatomic) float rate;
@property int scheduledStarts;
- (CMTime)currentTime;
@end
@implementation TestPCMSynchronizer
- (CMTime)currentTime {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    return self.observedTime;
}
- (void)setRate:(float)rate {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    _rate = rate;
}
- (void)setRate:(float)rate time:(CMTime)time {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    _rate = rate;
    self.observedTime = time;
}
- (void)setRate:(float)rate time:(CMTime)time atHostTime:(CMTime)host {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    assert(CMTIME_IS_NUMERIC(host));
    _rate = rate;
    // As AVSampleBufferRenderSynchronizer: until the host time it reads as
    // having run from earlier, so that it reaches `time` at `host`.
    self.observedTime = CMTimeSubtract(time, CMTimeSubtract(host, CMClockGetTime(CMClockGetHostTimeClock())));
    self.scheduledStarts++;
}
@end

@interface TestPCMRenderer : NSObject
@property(copy) dispatch_block_t callback;
@property int requests;
@property int flushes;
@property int64_t samples;
// Buffers, and those shorter than 100 ms.
@property int buffers, partial;
// Samples with which it has enough to start, and at which it takes no more.
@property int64_t sufficient, capacity;
@property(readonly) BOOL hasSufficientMediaDataForReliablePlaybackStart, readyForMoreMediaData;
@property CMTime lastEnd;
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)queue usingBlock:(dispatch_block_t)callback;
- (void)stopRequestingMediaData;
- (void)enqueueSampleBuffer:(CMSampleBufferRef)sample;
- (void)flush;
@end
@implementation TestPCMRenderer
- (BOOL)hasSufficientMediaDataForReliablePlaybackStart {
    return self.samples >= self.sufficient;
}
- (BOOL)readyForMoreMediaData {
    return self.samples < self.capacity;
}
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)queue usingBlock:(dispatch_block_t)callback {
    (void)queue;
    assert(dispatch_get_specific(&avfoundation_queue_key));
    self.requests++;
    self.callback = callback;
}
- (void)stopRequestingMediaData {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    self.callback = nil;
}
- (void)enqueueSampleBuffer:(CMSampleBufferRef)sample {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
    if (CMTIME_IS_NUMERIC(self.lastEnd))
        assert(CMTimeCompare(pts, self.lastEnd) >= 0);
    self.lastEnd = CMTimeAdd(pts, CMSampleBufferGetDuration(sample));
    self.samples += CMSampleBufferGetNumSamples(sample);
    self.buffers++;
    if (CMTimeCompare(CMSampleBufferGetDuration(sample), CMTimeMake(1, 10)) < 0)
        self.partial++;
}
- (void)flush {
    assert(dispatch_get_specific(&avfoundation_queue_key));
    self.lastEnd = kCMTimeInvalid;
    self.flushes++;
}
- (void)dealloc {
    [_callback release];
    [super dealloc];
}
@end

struct TestTimer {
    dispatch_block_t handler;
    int64_t delay, set_at;
    bool resumed, canceled;
};
static bool fail_timer_creation;
static int live_timers;
static struct TestTimer *timer_state(dispatch_source_t source) { return (void *)source; }
static dispatch_source_t test_timer_create(dispatch_source_type_t type, uintptr_t handle, unsigned long mask, dispatch_queue_t queue) {
    (void)handle;
    (void)mask;
    (void)queue;
    assert(type == DISPATCH_SOURCE_TYPE_TIMER);
    if (fail_timer_creation)
        return NULL;
    struct TestTimer *timer = calloc(1, sizeof(*timer));
    live_timers++;
    return (dispatch_source_t)timer;
}
static void test_timer_handler(dispatch_source_t source, dispatch_block_t handler) { timer_state(source)->handler = [handler copy]; }
static void test_timer_schedule(dispatch_source_t source, dispatch_time_t start, uint64_t interval, uint64_t leeway) {
    (void)leeway;
    assert(interval == DISPATCH_TIME_FOREVER);
    timer_state(source)->delay = start == DISPATCH_TIME_FOREVER ? -1 : (int64_t)start;
    timer_state(source)->set_at = now;
}
static dispatch_time_t test_timer_time(dispatch_time_t start, int64_t delta) {
    assert(start == DISPATCH_TIME_NOW && delta > 0);
    return delta;
}
static void test_timer_resume(dispatch_source_t source) { timer_state(source)->resumed = true; }
static void test_timer_cancel(dispatch_source_t source) {
    struct TestTimer *timer = timer_state(source);
    timer->canceled = true;
    // A pending callback must remain harmless once feeding is disabled.
    timer->handler();
}
static void test_timer_release(dispatch_source_t source) {
    struct TestTimer *timer = timer_state(source);
    assert(timer->resumed && timer->canceled);
    [timer->handler release];
    free(timer);
    live_timers--;
}

struct priv {
    TestPCMRenderer *renderer;
    TestPCMSynchronizer *synchronizer;
    dispatch_queue_t queue;
    CMAudioFormatDescriptionRef format_description;
    int64_t end_time_av, pcm_lookahead_ns, pcm_credit_ns, pcm_credit_time_ns;
    dispatch_source_t feed_timer;
    bool feed_enabled, pcm_holds, pcm_priming, pcm_eof;
    double opt_max_lookahead;
    struct avf_scheduled_start start;
    uint64_t start_generation;
    bool start_waiting, start_is_restart;
};
struct ao {
    struct priv *priv;
    int samplerate, sstride;
    double def_buffer;
    int reads, stops, reloads, primed;
    int available;
    bool eof, heard;
    int64_t read_samples, deadline;
    int64_t scheduled_start_ns;
};
static int ao_read_data(struct ao *ao, void **data, int count, int64_t deadline, bool *eof, bool pad, bool blocking) {
    assert(!pad && blocking && count > 0);
    int actual = MPMIN(count, ao->available);
    memset(data[0], 0, actual * ao->sstride);
    ao->available -= actual;
    *eof = ao->eof && !ao->available;
    ao->reads++;
    ao->read_samples += actual;
    ao->deadline = deadline;
    return actual;
}
static void ao_stop_streaming(struct ao *ao) { ao->stops++; }
static bool ao_is_playing(struct ao *ao) { return !ao->heard; }
static void ao_request_reload(struct ao *ao) { ao->reloads++; }
static void ao_prime_done(struct ao *ao, bool at_host_time) { ao->primed += at_host_time; }

// Records a start; the production one also arms a diagnostic timer.
static void begin_scheduled_start(struct ao *ao, int64_t at, int64_t media, const char *kind) {
    (void)kind;
    ao->priv->start = (struct avf_scheduled_start){.at_ns = at, .media_ns = media};
}
#define dispatch_source_create test_timer_create
#define dispatch_source_set_event_handler test_timer_handler
#define dispatch_source_set_timer test_timer_schedule
#define dispatch_source_cancel test_timer_cancel
#define dispatch_time test_timer_time
#undef dispatch_resume
#define dispatch_resume test_timer_resume
#undef dispatch_release
#define dispatch_release test_timer_release
#include "pcm.h"
#undef dispatch_release
#undef dispatch_resume
#undef dispatch_time

static void setup(struct ao *ao, struct priv *p, double lookahead, double latency, int samplerate) {
    now = MP_TIME_MS_TO_NS(10000);
    *p = (struct priv){.opt_max_lookahead = lookahead};
    *ao = (struct ao){.priv = p, .samplerate = samplerate, .sstride = 8, .def_buffer = 0.2, .available = INT_MAX};
    TestPCMSession.sharedInstance.outputLatency = latency;
    p->queue = dispatch_queue_create("pcm-regression", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(p->queue, &avfoundation_queue_key, p, NULL);
    p->renderer = [TestPCMRenderer new];
    p->renderer.sufficient = p->renderer.capacity = INT64_MAX;
    p->synchronizer = [TestPCMSynchronizer new];
    p->synchronizer.observedTime = kCMTimeZero;
    AudioStreamBasicDescription asbd = {
        .mSampleRate = samplerate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 8,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 8,
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 32,
    };
    assert(CMAudioFormatDescriptionCreate(NULL, &asbd, 0, NULL, 0, NULL, NULL, &p->format_description) == noErr);
    assert(pcm_init_feeding(ao));
}

static void teardown(struct ao *ao) {
    struct priv *p = ao->priv;
    dispatch_sync(p->queue, ^{
      pcm_stop(ao);
    });
    int requests = p->renderer.requests;
    pcm_uninit_feeding(ao);
    assert(!p->feed_timer && !p->feed_enabled && p->renderer.requests == requests);
    [p->renderer release];
    [p->synchronizer release];
    CFRelease(p->format_description);
    dispatch_release(p->queue);
    assert(!live_timers);
}

// Deliver callbacks as aggressively as an always-ready renderer can request.
static void pump(struct ao *ao) {
    struct priv *p = ao->priv;
    dispatch_sync(p->queue, ^{
      int calls = 0;
      while (p->renderer.callback) {
          assert(++calls < 1000);
          dispatch_block_t callback = [p->renderer.callback copy];
          callback();
          [callback release];
      }
    });
}

static void tick(struct ao *ao, int64_t elapsed, CMTime mediaTime) {
    struct priv *p = ao->priv;
    now += elapsed;
    p->synchronizer.observedTime = mediaTime;
    dispatch_sync(p->queue, ^{
      struct TestTimer *timer = timer_state(p->feed_timer);
      assert(timer->delay >= 0 && !timer->canceled);
      timer->handler();
    });
    pump(ao);
}

static void test_route_budget(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, PCM_DEFAULT_LOOKAHEAD, 2, 44100);
    assert(p.pcm_lookahead_ns == (TEST_MOBILE ? MP_TIME_MS_TO_NS(4000) : 0));
    teardown(&a);
    setup(&a, &p, 2, 0, 48000);
    assert(p.pcm_lookahead_ns == MP_TIME_MS_TO_NS(2000));
    teardown(&a);
    setup(&a, &p, 2, NAN, 48000);
    assert(p.pcm_lookahead_ns == MP_TIME_MS_TO_NS(2000));
    teardown(&a);
    setup(&a, &p, 0, 2, 48000);
    assert(!p.pcm_lookahead_ns);
    teardown(&a);
    setup(&a, &p, 2, 2, 48000);
    pcm_uninit_feeding(&a);
    fail_timer_creation = true;
    assert(!pcm_init_feeding(&a) && !p.feed_timer);
    fail_timer_creation = false;
    assert(pcm_init_feeding(&a));
    teardown(&a);
}

static void test_frozen_clock(void) {
    for (int rate = 44100; rate <= 48000; rate += 3900) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, 2, 2, rate);
        pcm_start(&a);
        pump(&a);
        int64_t expected = p.pcm_lookahead_ns * rate / 1000000000;
        assert(a.read_samples == expected && p.end_time_av == p.pcm_lookahead_ns);
        assert(timer_state(p.feed_timer)->delay == PCM_READ_NS);
        for (int i = 0; i < 100; i++)
            tick(&a, PCM_READ_NS, kCMTimeZero);
        assert(a.read_samples == expected && !a.stops && !a.reloads);
        // Standing half a millisecond before the next read, it isn't asked for
        // the time every half a millisecond.
        tick(&a, PCM_READ_NS, CMTimeMake(995, 10000));
        assert(a.read_samples == expected && timer_state(p.feed_timer)->delay == PCM_RETRY_NS);
        teardown(&a);
    }
}

static void test_runaway_clock(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    pcm_start(&a);
    pump(&a);
    int64_t initial = a.read_samples;
    // The renderer clock races ahead by 100 s for every 50 ms of host time.
    for (int i = 1; i <= 200; i++) {
        tick(&a, MP_TIME_MS_TO_NS(50), CMTimeMake(i * 100, 1));
        assert(a.read_samples <= initial + (int64_t)i * 2424);
    }
    assert(a.read_samples == initial + 101 * a.samplerate / 10);
    teardown(&a);
}

static void test_steady_playback(void) {
    for (int clock_rate = 995; clock_rate <= 1005; clock_rate += 5) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, 2, 2, 44100);
        pcm_start(&a);
        pump(&a);
        int64_t initial = a.read_samples;
        // The independent audio clock can drift relative to the host clock.
        for (int i = 1; i <= 12000; i++) {
            CMTime media_time = CMTimeMake((int64_t)i * clock_rate, 20000);
            tick(&a, MP_TIME_MS_TO_NS(50), media_time);
            int64_t expected = initial + (int64_t)i * a.samplerate * clock_rate / 20000;
            // Whole reads: up to one of them is still to come.
            assert(a.read_samples <= expected + 1 && a.read_samples > expected - a.samplerate / 10);
            assert(p.end_time_av <= p.pcm_lookahead_ns + CMTimeGetNanoseconds(media_time));
        }
        assert(!a.stops && !a.reloads && !p.renderer.partial);
        teardown(&a);
    }
}

static void test_short_reads_and_eof(void) {
    for (int bounded = 0; bounded <= 1; bounded++) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, bounded ? 2 : 0, 2, 48000);
        a.available = 1200;
        pcm_start(&a);
        pump(&a);
        assert(a.reads == 1 && a.read_samples == 1200 && !a.stops);
        assert(timer_state(p.feed_timer)->delay == PCM_RETRY_NS);
        tick(&a, PCM_RETRY_NS, kCMTimeZero);
        assert(a.reads == 2 && a.read_samples == 1200);
        a.available = 2400;
        a.eof = true;
        tick(&a, PCM_RETRY_NS, kCMTimeZero);
        assert(a.read_samples == 3600 && p.renderer.samples == 3600);
        // Read to the end isn't heard to the end.
        assert(!a.stops && p.feed_enabled && timer_state(p.feed_timer)->delay == PCM_RETRY_NS);
        a.heard = true;
        tick(&a, PCM_RETRY_NS, kCMTimeZero);
        assert(a.stops == 1 && !p.feed_enabled && timer_state(p.feed_timer)->delay == -1);
        // A callback queued before EOF cannot pull again.
        dispatch_sync(p.queue, ^{
          feed(&a);
        });
        assert(a.reads == 4);
        teardown(&a);
    }
}

static void test_pause_seek_and_teardown(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    pcm_start(&a);
    pump(&a);
    int64_t samples = a.read_samples, end = p.end_time_av;
    pcm_set_pause(&a, true);
    assert(!p.feed_enabled && !p.synchronizer.rate && timer_state(p.feed_timer)->delay == -1);
    now += MP_TIME_MS_TO_NS(60000);
    // Even if the platform clock jumps while paused, a late callback and a
    // subsequent resume cannot spend the paused minute as fresh feed credit.
    p.synchronizer.observedTime = CMTimeMake(end, 1000000000);
    dispatch_sync(p.queue, ^{
      feed(&a);
    });
    assert(a.read_samples == samples);
    pcm_set_pause(&a, false);
    pump(&a);
    assert(a.read_samples == samples && p.end_time_av == end && p.renderer.flushes == 0);
    // A seek flushes the old epoch, then gives the new one a bounded preroll.
    dispatch_sync(p.queue, ^{
      pcm_stop(&a);
    });
    p.synchronizer.observedTime = CMTimeMake(60, 1);
    pcm_start(&a);
    pump(&a);
    assert(a.read_samples == 2 * samples && p.renderer.flushes == 1);
    assert(p.end_time_av == MP_TIME_MS_TO_NS(60000) + p.pcm_lookahead_ns);
    teardown(&a);
}

// The clock runs while the renderer asks for nothing.
static void play_unfed(struct priv *p, int64_t elapsed) {
    now += elapsed;
    p->synchronizer.observedTime = CMTimeAdd(p->synchronizer.observedTime, CMTimeMake(elapsed, 1000000000));
}

// What played since the last read can be read ahead again after a pause, or
// each pause leaves less queued. The pause itself adds nothing.
static void test_repeated_pauses(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 0, 48000);
    pcm_start(&a);
    pump(&a);
    int64_t initial = a.read_samples, played = 0;
    for (int i = 0; i < 20; i++) {
        play_unfed(&p, MP_TIME_MS_TO_NS(600));
        played += MP_TIME_MS_TO_NS(600);
        pcm_set_pause(&a, true);
        now += MP_TIME_MS_TO_NS(200);
        if (i % 2)
            pcm_set_pause(&a, true); // pressed twice
        now += MP_TIME_MS_TO_NS(1000);
        pcm_set_pause(&a, false);
        // The 1% allowance is all that may be read on top of what played.
        int64_t lead = p.end_time_av - played;
        assert(lead + p.pcm_credit_ns <= p.pcm_lookahead_ns + played / 100);
        pump(&a);
        assert(p.end_time_av == played + p.pcm_lookahead_ns);
        assert(a.read_samples == initial + played * a.samplerate / 1000000000);
    }
    teardown(&a);
}

// Real time in steps of 0.2 ms, about how often a renderer that is always ready
// asked on an Apple TV. The source gets `frame` samples at a time, at `speed`
// times the rate (0: it always has more).
static void play(struct ao *ao, int64_t duration, int frame, double speed) {
    struct priv *p = ao->priv;
    const int64_t step = 200000;
    double decoded = 0;
    for (int64_t t = 0; t < duration; t += step) {
        now += step;
        if (p->synchronizer.rate)
            p->synchronizer.observedTime = CMTimeAdd(p->synchronizer.observedTime, CMTimeMake(step, 1000000000));
        for (decoded += speed * ao->samplerate * step / 1e9; frame && decoded >= frame; decoded -= frame)
            ao->available += frame;
        dispatch_sync(p->queue, ^{
          struct TestTimer *timer = timer_state(p->feed_timer);
          if (p->renderer.callback) {
              dispatch_block_t callback = [p->renderer.callback copy];
              callback();
              [callback release];
          } else if (timer->delay >= 0 && now >= timer->set_at + timer->delay) {
              timer->handler();
          }
        });
    }
}

static int64_t queued(struct priv *p) { return p->end_time_av - CMTimeGetNanoseconds(p->synchronizer.observedTime); }

// tvOS falls behind on thousands of tiny buffers a second and throws them away,
// so a read is whole or waits, whatever holds it back: the limit on what is
// queued, the balance after pauses, or a start at a host time.
static void test_whole_reads(void) {
    for (int rate = 44100; rate <= 48000; rate += 3900) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, 2, 0, rate);
        pcm_start(&a);
        play(&a, MP_TIME_MS_TO_NS(5000), 0, 0);
        for (int i = 0; i < 12; i++) {
            // The renderer doesn't ask before a pause, so the balance is short.
            play_unfed(&p, MP_TIME_MS_TO_NS(30 + 70 * i));
            pcm_set_pause(&a, true);
            now += MP_TIME_MS_TO_NS(500);
            a.scheduled_start_ns = i % 2 ? now + MP_TIME_MS_TO_NS(300) : 0;
            pcm_set_pause(&a, false);
            play(&a, MP_TIME_MS_TO_NS(1500), 0, 0);
        }
        // Little is queued and the balance is empty.
        p.synchronizer.observedTime = CMTimeMake(p.end_time_av - MP_TIME_MS_TO_NS(150), 1000000000);
        p.pcm_credit_ns = 0;
        int before = p.renderer.buffers;
        play(&a, MP_TIME_MS_TO_NS(5000), 0, 0);
        assert(p.renderer.buffers - before <= 51);
        assert(!p.renderer.partial && a.read_samples == (int64_t)p.renderer.buffers * rate / 10);
        teardown(&a);
    }
}

// The clock reads a minute early once. The next read isn't put off by that.
static void test_early_clock(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 0, 48000);
    pcm_start(&a);
    play(&a, MP_TIME_MS_TO_NS(3000), 0, 0);
    CMTime right = p.synchronizer.observedTime;
    p.synchronizer.observedTime = CMTimeSubtract(right, CMTimeMake(60, 1));
    dispatch_sync(p.queue, ^{
      feed(&a);
    });
    p.synchronizer.observedTime = right;
    play(&a, MP_TIME_MS_TO_NS(200), 0, 0);
    assert(queued(&p) > p.pcm_lookahead_ns - PCM_READ_NS && !p.renderer.partial);
    teardown(&a);
}

// What an empty source has is taken as it is, but not in crumbs: while enough
// is queued, a whole read's time goes by first. Little is queued: every 10 ms.
static void test_empty_source(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 0, 48000);
    a.available = 96000;
    pcm_start(&a);
    // Decoded in frames of 40 samples (TrueHD), a tenth slower than it plays.
    play(&a, MP_TIME_MS_TO_NS(10000), 40, 0.9);
    assert(queued(&p) > MP_TIME_MS_TO_NS(700) && p.renderer.buffers <= 20 + 101);
    int before = p.renderer.buffers;
    play(&a, MP_TIME_MS_TO_NS(10000), 40, 0.9);
    assert(queued(&p) < MP_TIME_MS_TO_NS(200) && p.renderer.buffers - before <= 1000);
    // It catches up: whole reads again.
    play(&a, MP_TIME_MS_TO_NS(5000), 40, 3);
    before = p.renderer.partial;
    play(&a, MP_TIME_MS_TO_NS(5000), 40, 3);
    assert(p.renderer.partial == before && queued(&p) > MP_TIME_MS_TO_NS(1890));
    teardown(&a);
}

// A limit below one read would never allow it.
static void test_small_limit(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 0, 0, 48000);
    pcm_uninit_feeding(&a);
    p.opt_max_lookahead = 0.05;
    a.def_buffer = 0;
    assert(pcm_init_feeding(&a));
    pcm_start(&a);
    play(&a, MP_TIME_MS_TO_NS(5000), 0, 0);
    assert(queued(&p) > 0 && !p.renderer.partial && a.read_samples >= 5 * 48000);
    teardown(&a);
}

// unpause-host-time: a cold start runs the synchronizer from its position at
// the host time and enqueues from there before it; a pause before the start
// stops at that position; a start without a time runs at once.
static void test_scheduled_start(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    p.synchronizer.observedTime = CMTimeMake(30, 1);
    int64_t at = now + MP_TIME_MS_TO_NS(400);
    a.scheduled_start_ns = at;
    pcm_start(&a);
    assert(p.synchronizer.scheduledStarts == 1 && p.synchronizer.rate == 1);
    assert(p.start.at_ns == at && p.start.media_ns == MP_TIME_MS_TO_NS(30000));
    // It reads 400 ms earlier now, yet the queue starts at the start position.
    assert(CMTimeGetSeconds(p.synchronizer.observedTime) < 29.7);
    pump(&a);
    assert(a.reads > 0 && p.end_time_av == MP_TIME_MS_TO_NS(30000) + p.pcm_lookahead_ns);
    pcm_set_pause(&a, true);
    assert(!p.synchronizer.rate && !p.start.at_ns);
    assert(CMTimeCompare(p.synchronizer.observedTime, CMTimeMake(30, 1)) == 0);
    a.scheduled_start_ns = 0;
    pcm_set_pause(&a, false);
    assert(p.synchronizer.scheduledStarts == 1 && p.synchronizer.rate == 1);
    teardown(&a);
}

// AOCONTROL_PRIME: samples are queued with the clock stopped until there are
// enough, and the start plays from the first of them.
static void test_prime(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    p.synchronizer.observedTime = CMTimeMake(30, 1);
    p.renderer.sufficient = 24000;
    assert(pcm_prime(&a) == CONTROL_TRUE);
    pump(&a);
    assert(a.primed == 1 && a.read_samples == 24000 && !p.synchronizer.rate);
    assert(!p.feed_enabled && !a.stops);
    // The start keeps what is queued, gives the clock a host time (a plain
    // rate change starts it late) and feeds on from the last sample.
    pcm_start(&a);
    assert(p.synchronizer.scheduledStarts == 1 && p.synchronizer.rate == 1);
    assert(p.end_time_av == MP_TIME_MS_TO_NS(30500) && !p.renderer.flushes);
    pump(&a);
    assert(p.end_time_av == MP_TIME_MS_TO_NS(30000) + p.pcm_lookahead_ns && a.primed == 1);
    teardown(&a);

    // A host-time start runs from the first queued sample.
    setup(&a, &p, 2, 2, 48000);
    p.synchronizer.observedTime = CMTimeMake(30, 1);
    p.renderer.sufficient = 24000;
    assert(pcm_prime(&a) == CONTROL_TRUE);
    pump(&a);
    a.scheduled_start_ns = now + MP_TIME_MS_TO_NS(400);
    pcm_start(&a);
    assert(p.start.at_ns == a.scheduled_start_ns && p.start.media_ns == MP_TIME_MS_TO_NS(30000));
    assert(p.end_time_av == MP_TIME_MS_TO_NS(30500));
    teardown(&a);

    // Without "enough" from the renderer, priming ends when it is full, at the
    // read-ahead limit, or at the stream's end. A source that has nothing yet
    // doesn't end it.
    setup(&a, &p, 2, 2, 48000);
    p.renderer.capacity = 9600;
    assert(pcm_prime(&a) == CONTROL_TRUE);
    pump(&a);
    assert(a.primed == 1 && a.read_samples == 9600);
    teardown(&a);

    setup(&a, &p, 2, 2, 48000);
    assert(pcm_prime(&a) == CONTROL_TRUE);
    pump(&a);
    assert(a.primed == 1 && p.end_time_av == p.pcm_lookahead_ns);
    teardown(&a);

    setup(&a, &p, 2, 2, 48000);
    a.available = 1200;
    assert(pcm_prime(&a) == CONTROL_TRUE);
    pump(&a);
    assert(!a.primed && a.read_samples == 1200);
    // The start waits for this, so it is asked again soon, however much is queued.
    a.available = 24000;
    tick(&a, PCM_RETRY_NS, kCMTimeZero);
    assert(!a.primed && a.read_samples == 25200 && timer_state(p.feed_timer)->delay == PCM_RETRY_NS);
    a.eof = true;
    tick(&a, PCM_RETRY_NS, kCMTimeZero);
    assert(a.primed == 1 && !a.stops); // not streaming yet
    teardown(&a);

    // A seek drops what was queued: the next start is cold.
    setup(&a, &p, 2, 2, 48000);
    p.renderer.sufficient = 24000;
    assert(pcm_prime(&a) == CONTROL_TRUE);
    pump(&a);
    dispatch_sync(p.queue, ^{
      pcm_stop(&a);
    });
    assert(!p.pcm_holds && !p.pcm_priming && p.renderer.flushes == 1);
    p.synchronizer.observedTime = CMTimeMake(60, 1);
    pcm_start(&a);
    pump(&a);
    assert(p.end_time_av == MP_TIME_MS_TO_NS(60000) + p.pcm_lookahead_ns);
    teardown(&a);
}

// The driver also pauses and unpauses a device that ran out before priming
// began. Unpausing starts from what is primed and keeps feeding, and a
// priming that hadn't finished no longer ends the feed.
static void test_unpause_while_priming(void) {
    for (int finished = 0; finished <= 1; finished++) {
        __block struct ao a;
        struct priv p;
        setup(&a, &p, 2, 2, 48000);
        pcm_start(&a);
        pump(&a);
        int64_t end = p.end_time_av;
        p.synchronizer.observedTime = CMTimeMake(end, 1000000000);
        pcm_set_pause(&a, true);
        p.renderer.sufficient = p.renderer.samples + 24000;
        a.available = finished ? 48000 : 1200;
        assert(pcm_prime(&a) == CONTROL_TRUE);
        pump(&a);
        assert(a.primed == finished);
        pcm_set_pause(&a, false);
        assert(!p.pcm_holds && !p.pcm_priming && p.feed_enabled);
        assert(p.synchronizer.scheduledStarts == 1 && p.synchronizer.rate == 1);
        p.synchronizer.observedTime = CMTimeMake(end, 1000000000);
        a.available = INT_MAX;
        pump(&a);
        assert(p.feed_enabled && a.primed == finished);
        // Full, up to less than a whole read.
        assert(p.end_time_av <= end + p.pcm_lookahead_ns && p.end_time_av > end + p.pcm_lookahead_ns - PCM_READ_NS);
        teardown(&a);
    }
}

static void test_invalid_clock_and_remaining_capacity(void) {
    __block struct ao a;
    struct priv p;
    setup(&a, &p, 2, 2, 48000);
    p.synchronizer.observedTime = kCMTimeInvalid;
    pcm_start(&a);
    pump(&a);
    assert(!a.reads && timer_state(p.feed_timer)->delay == PCM_RETRY_NS);
    tick(&a, PCM_RETRY_NS, kCMTimeZero);
    int64_t initial = a.read_samples;
    // Only 25 ms fits. A full 100 ms read would exceed the queue bound, so it
    // waits for the other 75.
    tick(&a, MP_TIME_MS_TO_NS(100), CMTimeMake(1, 40));
    assert(a.read_samples == initial && timer_state(p.feed_timer)->delay == MP_TIME_MS_TO_NS(75));
    tick(&a, MP_TIME_MS_TO_NS(75), CMTimeMake(1, 10));
    assert(a.read_samples == initial + 4800 && p.end_time_av == MP_TIME_MS_TO_NS(100) + p.pcm_lookahead_ns);
    teardown(&a);
}

int main(void) {
    @autoreleasepool {
        test_route_budget();
        test_frozen_clock();
        test_runaway_clock();
        test_steady_playback();
        test_short_reads_and_eof();
        test_pause_seek_and_teardown();
        test_repeated_pauses();
        test_whole_reads();
        test_early_clock();
        test_empty_source();
        test_small_limit();
        test_invalid_clock_and_remaining_capacity();
        test_scheduled_start();
        test_prime();
        test_unpause_while_priming();
    }
    printf("PCM feeder: 15 production checks passed (%s)\n", TEST_MOBILE ? "iOS/tvOS" : "macOS");
    return 0;
}
