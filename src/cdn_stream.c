// The data source behind cdn:// addresses (a custom stream of mpv, see mpv/stream_cb.h).
//
// mpv calls it on its own threads and expects them to block until there is data. Dart alone
// cannot do that, hence this file. It only waits and passes data on: it tells Dart when mpv
// opens, seeks, waits for more data or closes, Dart decides what to fetch from where and
// hands the data over with cdn_stream_write. See lib/services/cdn_source/cdn_stream.dart.
//
// Keep this file ASCII: MSVC reads it in the code page of the system.

#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#define EXPORT __declspec(dllexport)
static SRWLOCK mutex = SRWLOCK_INIT;
static CONDITION_VARIABLE changed = CONDITION_VARIABLE_INIT;
static void lock(void) { AcquireSRWLockExclusive(&mutex); }
static void unlock(void) { ReleaseSRWLockExclusive(&mutex); }
static void wait_change(void) { SleepConditionVariableSRW(&changed, &mutex, INFINITE, 0); }
static void notify_change(void) { WakeAllConditionVariable(&changed); }
#else
#include <pthread.h>
#define EXPORT __attribute__((visibility("default")))
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static void lock(void) { pthread_mutex_lock(&mutex); }
static void unlock(void) { pthread_mutex_unlock(&mutex); }
static void wait_change(void) { pthread_cond_wait(&changed, &mutex); }
static void notify_change(void) { pthread_cond_broadcast(&changed); }
#endif

// From mpv/client.h
enum { MPV_ERROR_LOADING_FAILED = -13 };

// From mpv/stream_cb.h
typedef struct mpv_stream_cb_info {
  void *cookie;
  int64_t (*read_fn)(void *cookie, char *buf, uint64_t nbytes);
  int64_t (*seek_fn)(void *cookie, int64_t offset);
  int64_t (*size_fn)(void *cookie);
  void (*close_fn)(void *cookie);
  void (*cancel_fn)(void *cookie);
} mpv_stream_cb_info;

// From the Dart SDK's dart_native_api.h, only the types used here
enum { Dart_CObject_kInt64 = 3, Dart_CObject_kString = 5, Dart_CObject_kArray = 6 };
typedef struct Dart_CObject {
  int32_t type;
  union {
    int64_t as_int64;
    const char *as_string;
    struct {
      intptr_t length;
      struct Dart_CObject **values;
    } as_array;
  } value;
} Dart_CObject;
typedef bool (*Dart_PostCObject)(int64_t port, Dart_CObject *message);

// Messages to Dart: [event, stream id, number of seeks, position or address]
enum { EVENT_OPEN, EVENT_SEEK, EVENT_WAITING, EVENT_CLOSE };

typedef struct chunk {
  struct chunk *next;
  int64_t length;
  int64_t offset;
  uint8_t data[];
} chunk;

typedef struct stream {
  struct stream *next;
  int64_t id;
  Dart_PostCObject post;
  int64_t port;
  int64_t position;
  int64_t size;   // -1 until it is known
  int64_t seeks;  // number of seeks, data fetched for an earlier one is dropped
  chunk *head;
  chunk *tail;
  bool ended;       // no more data after this
  bool cancelled;
  bool waiting;     // mpv has read everything and waits for more
  bool notify;      // send EVENT_WAITING once it does
} stream;

// The open streams. mpv gets an id instead of a pointer: it may still call on_cancel after
// on_close
static stream *streams;
static int64_t last_id;

static stream *find(int64_t id) {
  stream *s = streams;
  while (s && s->id != id) s = s->next;
  return s;
}

static bool post(const stream *s, int64_t event, int64_t position, const char *uri) {
  Dart_CObject type = {Dart_CObject_kInt64, {.as_int64 = event}};
  Dart_CObject id = {Dart_CObject_kInt64, {.as_int64 = s->id}};
  Dart_CObject seeks = {Dart_CObject_kInt64, {.as_int64 = s->seeks}};
  Dart_CObject argument = {Dart_CObject_kInt64, {.as_int64 = position}};
  if (uri) {
    argument.type = Dart_CObject_kString;
    argument.value.as_string = uri;
  }
  Dart_CObject *values[] = {&type, &id, &seeks, &argument};
  Dart_CObject message = {Dart_CObject_kArray, {.as_array = {4, values}}};
  return s->post(s->port, &message);
}

static void clear(stream *s) {
  while (s->head) {
    chunk *c = s->head;
    s->head = c->next;
    free(c);
  }
}

static int64_t on_read(void *cookie, char *buf, uint64_t nbytes) {
  int64_t length = 0;
  lock();
  stream *s = find((intptr_t)cookie);
  while (!s->head && !s->ended && !s->cancelled) {
    s->waiting = true;
    if (s->notify) {
      s->notify = false;
      unlock();
      post(s, EVENT_WAITING, 0, NULL);
      lock();
    } else {
      wait_change();
    }
  }
  s->waiting = false;
  chunk *c = s->head;
  if (c && !s->cancelled) {
    length = c->length - c->offset;
    if ((uint64_t)length > nbytes) length = (int64_t)nbytes;
    memcpy(buf, c->data + c->offset, (size_t)length);
    c->offset += length;
    s->position += length;
    if (c->offset == c->length) {
      s->head = c->next;
      free(c);
    }
  }
  unlock();
  return length;
}

static int64_t on_seek(void *cookie, int64_t offset) {
  lock();
  stream *s = find((intptr_t)cookie);
  bool moved = offset != s->position;
  if (moved) {
    clear(s);
    s->position = offset;
    s->seeks++;
    s->ended = false;
    s->notify = false;
  }
  unlock();
  if (moved) post(s, EVENT_SEEK, offset, NULL);
  return offset;
}

// mpv asks after it has read something, by then the size is known
static int64_t on_size(void *cookie) {
  lock();
  int64_t size = find((intptr_t)cookie)->size;
  unlock();
  return size;
}

// Playback stops. Comes from another thread, a waiting on_read has to return at once
static void on_cancel(void *cookie) {
  lock();
  stream *s = find((intptr_t)cookie);
  if (s) {
    s->cancelled = true;
    notify_change();
  }
  unlock();
}

static void on_close(void *cookie) {
  lock();
  stream *s = find((intptr_t)cookie);
  stream **link = &streams;
  while (*link != s) link = &(*link)->next;
  *link = s->next;
  unlock();
  post(s, EVENT_CLOSE, 0, NULL);
  clear(s);
  free(s);
}

// For mpv_stream_cb_add_ro, user_data is Dart's NativeApi.postCObject.
// The address starts with the port that receives the messages: cdn://port/...
EXPORT int cdn_stream_open(void *user_data, char *uri, mpv_stream_cb_info *info) {
  stream *s = calloc(1, sizeof(stream));
  if (!s) return MPV_ERROR_LOADING_FAILED;
  s->post = (Dart_PostCObject)user_data;
  s->port = strtoll(uri + strlen("cdn://"), NULL, 10);
  s->size = -1;
  lock();
  s->id = ++last_id;
  s->next = streams;
  streams = s;
  unlock();
  info->cookie = (void *)(intptr_t)s->id;
  info->read_fn = on_read;
  info->seek_fn = on_seek;
  info->size_fn = on_size;
  info->close_fn = on_close;
  info->cancel_fn = on_cancel;
  if (post(s, EVENT_OPEN, 0, uri)) return 0;
  on_close(info->cookie);
  return MPV_ERROR_LOADING_FAILED;
}

// Adds the next data, size is the size of the whole file
EXPORT void cdn_stream_write(int64_t id, int64_t seeks, int64_t size, const uint8_t *data,
                             int64_t length) {
  chunk *c = malloc(sizeof(chunk) + (size_t)length);
  if (c) {
    c->next = NULL;
    c->length = length;
    c->offset = 0;
    memcpy(c->data, data, (size_t)length);
  }
  lock();
  stream *s = find(id);
  if (s && s->seeks == seeks && !s->cancelled) {
    s->size = size;
    if (c) {
      if (s->head) {
        s->tail->next = c;
      } else {
        s->head = c;
      }
      s->tail = c;
      c = NULL;
    } else {
      // Out of memory: playback cannot continue with a piece missing
      s->cancelled = true;
    }
    notify_change();
  }
  unlock();
  free(c);
}

// There is no more data
EXPORT void cdn_stream_end(int64_t id, int64_t seeks) {
  lock();
  stream *s = find(id);
  if (s && s->seeks == seeks) {
    s->ended = true;
    notify_change();
  }
  unlock();
}

// Whether mpv waits for more data. If not, EVENT_WAITING follows once it does, unless it seeks
// or closes the stream before
EXPORT bool cdn_stream_is_waiting(int64_t id, int64_t seeks) {
  lock();
  stream *s = find(id);
  bool waiting = false;
  if (s && s->seeks == seeks) {
    waiting = s->waiting && !s->head;
    s->notify = !waiting;
  }
  unlock();
  return waiting;
}
