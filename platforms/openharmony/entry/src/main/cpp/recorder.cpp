#include "recorder.h"

#include "host_service_bridge.h"

#include <hilog/log.h>
#include <multimedia/player_framework/avcodec_audio_channel_layout.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <multimedia/player_framework/native_avcodec_audiocodec.h>
#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avformat.h>
#include <ohaudio/native_audiocapturer.h>
#include <ohaudio/native_audiostreambuilder.h>
#include <sys/stat.h>

#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#define REC_LOG_TAG "migo-host"
#define REC_LOGE(...) OH_LOG_Print(LOG_APP, LOG_ERROR, 0xF000, REC_LOG_TAG, __VA_ARGS__)
#define REC_LOGI(...) OH_LOG_Print(LOG_APP, LOG_INFO, 0xF000, REC_LOG_TAG, __VA_ARGS__)

namespace migo_ohos {
namespace {

/* What the library takes in one frame (MIGO_HOST_SERVICE_PAYLOAD_MAX_BYTES's sibling bound). */
constexpr size_t kMaxFrameBytes = 1024 * 1024;
/* How long finishing waits for the encoder's last packet. */
constexpr auto kFinishTimeout = std::chrono::seconds(10);

enum class Format { Pcm, Wav, Aac, Mp3 };

std::string escaped(const std::string &text) {
  std::string out;
  out.reserve(text.size() + 2);
  for (const char c : text) {
    if (c == '"' || c == '\\') {
      out += '\\';
      out += c;
    } else if (static_cast<unsigned char>(c) < 0x20) {
      char code[8];
      std::snprintf(code, sizeof code, "\\u%04x", static_cast<unsigned>(static_cast<unsigned char>(c)));
      out += code;
    } else {
      out += c;
    }
  }
  return out;
}

void post(uint32_t event, const std::string &json) {
  host_bridge_post_event(MIGO_HOST_SERVICE_RECORDER, event, json.c_str(), static_cast<uint32_t>(json.size()));
}

void post_plain(uint32_t event, uint32_t id) { post(event, "{\"recordingId\":" + std::to_string(id) + "}"); }

void post_error(uint32_t id, const std::string &reason) {
  post(MIGO_RECORDER_EVENT_ERROR, "{\"recordingId\":" + std::to_string(id) + ",\"errMsg\":\"recorderManager.start:fail " +
                                      escaped(reason) + "\"}");
}

/* AAC's sampling-frequency index, for the ADTS header; -1 for a rate AAC has none for. */
int frequency_index(int rate) {
  static constexpr int kRates[] = {96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000};
  for (int i = 0; i < 12; ++i) {
    if (kRates[i] == rate) return i;
  }
  return -1;
}

/* The 7-byte ADTS header of an AAC-LC frame `length` bytes long (the header included): what makes the packets an
 * encoder hands over a stream a player -- and content, frame by frame -- can read. */
void adts_header(uint8_t header[7], int frequency, int channels, size_t length) {
  header[0] = 0xFF;
  header[1] = 0xF1;  // MPEG-4, layer 0, no CRC
  header[2] = static_cast<uint8_t>((1 << 6) | (frequency << 2) | ((channels >> 2) & 1));  // AAC LC
  header[3] = static_cast<uint8_t>(((channels & 3) << 6) | ((length >> 11) & 3));
  header[4] = static_cast<uint8_t>((length >> 3) & 0xFF);
  header[5] = static_cast<uint8_t>(((length & 7) << 5) | 0x1F);
  header[6] = 0xFC;
}

void wav_header(uint8_t header[44], int rate, int channels, uint32_t data_bytes) {
  auto put32 = [&](int at, uint32_t v) {
    for (int i = 0; i < 4; ++i) header[at + i] = static_cast<uint8_t>(v >> (8 * i));
  };
  auto put16 = [&](int at, uint16_t v) {
    header[at] = static_cast<uint8_t>(v);
    header[at + 1] = static_cast<uint8_t>(v >> 8);
  };
  std::memcpy(header, "RIFF", 4);
  put32(4, 36 + data_bytes);
  std::memcpy(header + 8, "WAVEfmt ", 8);
  put32(16, 16);
  put16(20, 1);  // PCM
  put16(22, static_cast<uint16_t>(channels));
  put32(24, static_cast<uint32_t>(rate));
  put32(28, static_cast<uint32_t>(rate * channels * 2));
  put16(32, static_cast<uint16_t>(channels * 2));
  put16(34, 16);
  std::memcpy(header + 36, "data", 4);
  put32(40, data_bytes);
}

struct Recording {
  uint32_t id = 0;
  Format format = Format::Aac;
  int rate = 8000;
  int channels = 2;
  int bit_rate = 48000;
  uint64_t limit_frames = 0;
  size_t frame_bytes = 0;
  std::string path;
  FILE *file = nullptr;
  uint64_t data_bytes = 0;
  OH_AudioCapturer *capturer = nullptr;
  OH_AVCodec *codec = nullptr;
  bool adts = false;
  int frequency = 0;
  size_t input_bytes = 0;  // PCM bytes per encoder input buffer
  std::recursive_mutex mutex;
  std::condition_variable_any drained;
  std::vector<uint8_t> pcm;
  std::deque<std::pair<uint32_t, OH_AVBuffer *>> inputs;
  std::vector<uint8_t> frame;
  uint64_t captured = 0;  // sample frames taken in
  uint64_t encoded = 0;   // sample frames handed to the encoder
  bool paused = false;
  bool stopping = false;
  /* Wall-clock time recorded, pauses left out: the duration is a limit in real time, kept whether or not the
   * microphone delivers (the emulator's gives no samples at all). */
  uint64_t active_ms = 0;
  uint64_t limit_ms = 0;
  bool eos_sent = false;
  bool eos_seen = false;
  bool failed = false;
};

std::mutex g_mutex;
std::shared_ptr<Recording> g_current;

/* The bytes content is handed as frames of about frame_bytes, `last` with what is left. */
void hand_over(Recording &rec, const uint8_t *data, size_t length, bool last) {
  if (rec.frame_bytes == 0) return;
  rec.frame.insert(rec.frame.end(), data, data + length);
  bool flagged = false;
  while (rec.frame.size() >= rec.frame_bytes || (last && !rec.frame.empty())) {
    const size_t take = std::min({rec.frame.size(), rec.frame_bytes, kMaxFrameBytes});
    MigoRecorderFrame frame;
    std::memset(&frame, 0, sizeof frame);
    frame.struct_size = static_cast<uint32_t>(sizeof frame);
    frame.abi_version = MIGO_ABI_VERSION_CURRENT;
    frame.recording_id = rec.id;
    frame.is_last_frame = last && take == rec.frame.size() ? 1U : 0U;
    flagged = frame.is_last_frame != 0U;
    frame.data = rec.frame.data();
    frame.length = static_cast<uint32_t>(take);
    host_bridge_post_recorder_frame(frame);
    rec.frame.erase(rec.frame.begin(), rec.frame.begin() + static_cast<long>(take));
  }
  if (last && !flagged) {
    // Nothing was left over to flag: the last frame is empty, as the header allows.
    MigoRecorderFrame frame;
    std::memset(&frame, 0, sizeof frame);
    frame.struct_size = static_cast<uint32_t>(sizeof frame);
    frame.abi_version = MIGO_ABI_VERSION_CURRENT;
    frame.recording_id = rec.id;
    frame.is_last_frame = 1U;
    host_bridge_post_recorder_frame(frame);
  }
}

void write_out(Recording &rec, const uint8_t *data, size_t length) {
  if (rec.file != nullptr && std::fwrite(data, 1, length, rec.file) != length) {
    rec.failed = true;
  }
  rec.data_bytes += length;
  hand_over(rec, data, length, false);
}

/* Hand the encoder what it can take: whole input frames, then, stopping, what is left -- made a whole frame with
 * silence, since the encoders take nothing shorter (measured: a 640-sample remainder came back as no AAC at all) --
 * and the end. */
void feed(Recording &rec) {
  if (rec.stopping && !rec.pcm.empty() && rec.pcm.size() % rec.input_bytes != 0) {
    rec.pcm.resize((rec.pcm.size() / rec.input_bytes + 1) * rec.input_bytes, 0);
  }
  while (!rec.inputs.empty() && !rec.eos_sent) {
    const bool whole = rec.pcm.size() >= rec.input_bytes;
    if (!whole && !rec.stopping) return;
    auto [index, buffer] = rec.inputs.front();
    rec.inputs.pop_front();
    OH_AVCodecBufferAttr attr;
    std::memset(&attr, 0, sizeof attr);
    attr.pts = static_cast<int64_t>(rec.encoded * 1000000ULL / static_cast<uint64_t>(rec.rate));
    const size_t take = std::min({rec.pcm.size(), rec.input_bytes, static_cast<size_t>(OH_AVBuffer_GetCapacity(buffer))});
    if (take > 0) {
      std::memcpy(OH_AVBuffer_GetAddr(buffer), rec.pcm.data(), take);
      rec.pcm.erase(rec.pcm.begin(), rec.pcm.begin() + static_cast<long>(take));
      rec.encoded += take / static_cast<size_t>(2 * rec.channels);
      attr.size = static_cast<int32_t>(take);
    }
    if (take == 0) {
      attr.flags = AVCODEC_BUFFER_FLAGS_EOS;
      rec.eos_sent = true;
    }
    OH_AVBuffer_SetBufferAttr(buffer, &attr);
    const OH_AVErrCode pushed = OH_AudioCodec_PushInputBuffer(rec.codec, index);
    if (pushed != AV_ERR_OK) {
      REC_LOGE("recorder: the encoder refused input: %{public}d", static_cast<int>(pushed));
      rec.failed = true;
      rec.eos_seen = true;
      rec.drained.notify_all();
      return;
    }
  }
}

void on_codec_error(OH_AVCodec *, int32_t code, void *user) {
  auto *rec = static_cast<Recording *>(user);
  REC_LOGE("recorder: the encoder failed: %{public}d", code);
  const std::lock_guard<std::recursive_mutex> lock(rec->mutex);
  rec->failed = true;
  rec->eos_seen = true;
  rec->drained.notify_all();
}

void on_codec_format(OH_AVCodec *, OH_AVFormat *, void *) {}

void on_codec_input(OH_AVCodec *, uint32_t index, OH_AVBuffer *buffer, void *user) {
  auto *rec = static_cast<Recording *>(user);
  const std::lock_guard<std::recursive_mutex> lock(rec->mutex);
  rec->inputs.emplace_back(index, buffer);
  feed(*rec);
}

void on_codec_output(OH_AVCodec *codec, uint32_t index, OH_AVBuffer *buffer, void *user) {
  auto *rec = static_cast<Recording *>(user);
  OH_AVCodecBufferAttr attr;
  std::memset(&attr, 0, sizeof attr);
  OH_AVBuffer_GetBufferAttr(buffer, &attr);
  {
    const std::lock_guard<std::recursive_mutex> lock(rec->mutex);
    if ((attr.flags & AVCODEC_BUFFER_FLAGS_CODEC_DATA) == 0 && attr.size > 0) {
      const uint8_t *data = OH_AVBuffer_GetAddr(buffer) + attr.offset;
      if (rec->adts) {
        std::vector<uint8_t> packet(7 + static_cast<size_t>(attr.size));
        adts_header(packet.data(), rec->frequency, rec->channels, packet.size());
        std::memcpy(packet.data() + 7, data, static_cast<size_t>(attr.size));
        write_out(*rec, packet.data(), packet.size());
      } else {
        write_out(*rec, data, static_cast<size_t>(attr.size));
      }
    }
    if ((attr.flags & AVCODEC_BUFFER_FLAGS_EOS) != 0) {
      rec->eos_seen = true;
      rec->drained.notify_all();
    }
  }
  OH_AudioCodec_FreeOutputBuffer(codec, index);
}

void finish(const std::shared_ptr<Recording> &rec, bool report);

/* Ends the recording when its duration is up in real time, if its samples have not ended it first. */
void watch(std::weak_ptr<Recording> watched) {
  constexpr uint64_t kTickMs = 50;
  for (;;) {
    std::this_thread::sleep_for(std::chrono::milliseconds(kTickMs));
    const std::shared_ptr<Recording> rec = watched.lock();
    if (!rec) return;
    {
      const std::lock_guard<std::recursive_mutex> lock(rec->mutex);
      if (rec->stopping) return;
      if (!rec->paused) rec->active_ms += kTickMs;
      if (rec->active_ms < rec->limit_ms) continue;
    }
    finish(rec, true);
    return;
  }
}

void on_read(OH_AudioCapturer *, void *user, void *data, int32_t size) {
  auto *rec = static_cast<Recording *>(user);
  bool limit = false;
  {
    const std::lock_guard<std::recursive_mutex> lock(rec->mutex);
    if (rec->stopping || rec->paused || size <= 0) return;
    const size_t per_frame = static_cast<size_t>(2 * rec->channels);
    uint64_t frames = static_cast<size_t>(size) / per_frame;
    if (rec->captured + frames >= rec->limit_frames) {
      frames = rec->limit_frames - rec->captured;
      limit = true;
    }
    rec->captured += frames;
    const size_t bytes = static_cast<size_t>(frames) * per_frame;
    const auto *samples = static_cast<const uint8_t *>(data);
    if (rec->codec == nullptr) {
      write_out(*rec, samples, bytes);
    } else {
      rec->pcm.insert(rec->pcm.end(), samples, samples + bytes);
      feed(*rec);
    }
  }
  if (limit) {
    // The duration is up: finished off this thread, which the capturer's stop would wait on.
    std::shared_ptr<Recording> current;
    {
      const std::lock_guard<std::mutex> lock(g_mutex);
      if (g_current.get() == rec) current = g_current;
    }
    if (current) std::thread([current] { finish(current, true); }).detach();
  }
}

void on_interrupt(OH_AudioCapturer *, void *user, OH_AudioInterrupt_ForceType, OH_AudioInterrupt_Hint hint) {
  auto *rec = static_cast<Recording *>(user);
  if (hint == AUDIOSTREAM_INTERRUPT_HINT_PAUSE || hint == AUDIOSTREAM_INTERRUPT_HINT_STOP) {
    post_plain(MIGO_RECORDER_EVENT_INTERRUPTION_BEGIN, rec->id);
  } else if (hint == AUDIOSTREAM_INTERRUPT_HINT_RESUME) {
    post_plain(MIGO_RECORDER_EVENT_INTERRUPTION_END, rec->id);
  }
}

void on_capture_error(OH_AudioCapturer *, void *user, OH_AudioStream_Result error) {
  auto *rec = static_cast<Recording *>(user);
  REC_LOGE("recorder: the capturer failed: %{public}d", static_cast<int>(error));
  const std::lock_guard<std::recursive_mutex> lock(rec->mutex);
  rec->failed = true;
}

/* The recording ends: the capturer stops, the encoder drains, the file is closed; with `report`, content hears its
 * last frame and STOP (or ERROR). Once. */
void finish(const std::shared_ptr<Recording> &rec, bool report) {
  {
    const std::lock_guard<std::mutex> lock(g_mutex);
    if (g_current != rec) return;
    g_current.reset();
  }
  REC_LOGI("recorder %{public}u: finishing (%{public}llu frames in, %{public}llu encoded)", rec->id,
           static_cast<unsigned long long>(rec->captured), static_cast<unsigned long long>(rec->encoded));
  {
    const std::lock_guard<std::recursive_mutex> lock(rec->mutex);
    rec->stopping = true;
  }
  if (rec->capturer != nullptr) {
    OH_AudioCapturer_Stop(rec->capturer);
    OH_AudioCapturer_Release(rec->capturer);
    rec->capturer = nullptr;
  }
  if (rec->codec != nullptr) {
    std::unique_lock<std::recursive_mutex> lock(rec->mutex);
    feed(*rec);
    const bool drained = rec->drained.wait_for(lock, kFinishTimeout, [&] { return rec->eos_seen; });
    lock.unlock();
    REC_LOGI("recorder %{public}u: encoder %{public}s", rec->id, drained ? "drained" : "did not drain in time");
    OH_AudioCodec_Stop(rec->codec);
    OH_AudioCodec_Destroy(rec->codec);
    rec->codec = nullptr;
  }
  const std::lock_guard<std::recursive_mutex> lock(rec->mutex);
  if (rec->file != nullptr) {
    if (rec->format == Format::Wav) {
      uint8_t header[44];
      wav_header(header, rec->rate, rec->channels, static_cast<uint32_t>(rec->data_bytes));
      if (std::fseek(rec->file, 0, SEEK_SET) != 0 || std::fwrite(header, 1, 44, rec->file) != 44) rec->failed = true;
    }
    if (std::fclose(rec->file) != 0) rec->failed = true;
    rec->file = nullptr;
  }
  if (!report) {
    std::remove(rec->path.c_str());
    return;
  }
  if (rec->failed) {
    std::remove(rec->path.c_str());
    post_error(rec->id, "the recording could not be written");
    return;
  }
  hand_over(*rec, nullptr, 0, true);
  struct stat info;
  const long long size = ::stat(rec->path.c_str(), &info) == 0 ? static_cast<long long>(info.st_size) : 0;
  // To the nearest millisecond.
  const uint64_t duration = (rec->captured * 1000ULL + static_cast<uint64_t>(rec->rate) / 2) / static_cast<uint64_t>(rec->rate);
  post(MIGO_RECORDER_EVENT_STOP, "{\"recordingId\":" + std::to_string(rec->id) + ",\"tempFilePath\":\"" +
                                     escaped(rec->path) + "\",\"duration\":" + std::to_string(duration) +
                                     ",\"fileSize\":" + std::to_string(size) + "}");
}

/* Why the encoder cannot be made for `rec`, or "" once it runs. */
std::string open_encoder(Recording &rec) {
  // MP3 where the system encodes it; AAC otherwise, as the Linux host records it.
  if (rec.format == Format::Mp3) {
    rec.codec = OH_AudioCodec_CreateByMime(OH_AVCODEC_MIMETYPE_AUDIO_MPEG, true);
    if (rec.codec != nullptr) {
      rec.input_bytes = static_cast<size_t>(1152 * 2 * rec.channels);
    } else {
      REC_LOGI("recorder: no MP3 encoder here; AAC instead");
      rec.format = Format::Aac;
    }
  }
  if (rec.codec == nullptr) {
    rec.frequency = frequency_index(rec.rate);
    if (rec.frequency < 0) return "invalid audio parameters";
    rec.codec = OH_AudioCodec_CreateByMime(OH_AVCODEC_MIMETYPE_AUDIO_AAC, true);
    if (rec.codec == nullptr) return "there is no AAC encoder";
    rec.adts = true;
    rec.input_bytes = static_cast<size_t>(1024 * 2 * rec.channels);
  }
  OH_AVCodecCallback callbacks = {on_codec_error, on_codec_format, on_codec_input, on_codec_output};
  if (OH_AudioCodec_RegisterCallback(rec.codec, callbacks, &rec) != AV_ERR_OK) return "the encoder could not start";
  OH_AVFormat *format = OH_AVFormat_Create();
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_AUD_CHANNEL_COUNT, rec.channels);
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_AUD_SAMPLE_RATE, rec.rate);
  OH_AVFormat_SetLongValue(format, OH_MD_KEY_BITRATE, rec.bit_rate);
  OH_AVFormat_SetIntValue(format, OH_MD_KEY_AUDIO_SAMPLE_FORMAT, SAMPLE_S16LE);
  OH_AVFormat_SetLongValue(format, OH_MD_KEY_CHANNEL_LAYOUT, rec.channels == 1 ? CH_LAYOUT_MONO : CH_LAYOUT_STEREO);
  if (rec.adts) OH_AVFormat_SetIntValue(format, OH_MD_KEY_PROFILE, AAC_PROFILE_LC);
  const OH_AVErrCode configured = OH_AudioCodec_Configure(rec.codec, format);
  OH_AVFormat_Destroy(format);
  if (configured != AV_ERR_OK) return "invalid audio parameters";
  if (OH_AudioCodec_Prepare(rec.codec) != AV_ERR_OK || OH_AudioCodec_Start(rec.codec) != AV_ERR_OK) {
    return "the encoder could not start";
  }
  REC_LOGI("recorder: %{public}s encoder running", rec.adts ? "AAC" : "MP3");
  return "";
}

std::string open_capturer(Recording &rec) {
  OH_AudioStreamBuilder *builder = nullptr;
  if (OH_AudioStreamBuilder_Create(&builder, AUDIOSTREAM_TYPE_CAPTURER) != AUDIOSTREAM_SUCCESS) {
    return "the microphone is not available";
  }
  OH_AudioStreamBuilder_SetSamplingRate(builder, rec.rate);
  OH_AudioStreamBuilder_SetChannelCount(builder, rec.channels);
  OH_AudioStreamBuilder_SetSampleFormat(builder, AUDIOSTREAM_SAMPLE_S16LE);
  OH_AudioStreamBuilder_SetEncodingType(builder, AUDIOSTREAM_ENCODING_TYPE_RAW);
  OH_AudioStreamBuilder_SetCapturerInfo(builder, AUDIOSTREAM_SOURCE_TYPE_MIC);
  OH_AudioStreamBuilder_SetCapturerReadDataCallback(builder, on_read, &rec);
  OH_AudioStreamBuilder_SetCapturerInterruptCallback(builder, on_interrupt, &rec);
  OH_AudioStreamBuilder_SetCapturerErrorCallback(builder, on_capture_error, &rec);
  const OH_AudioStream_Result made = OH_AudioStreamBuilder_GenerateCapturer(builder, &rec.capturer);
  OH_AudioStreamBuilder_Destroy(builder);
  if (made != AUDIOSTREAM_SUCCESS || rec.capturer == nullptr) return "the microphone is not available";
  if (OH_AudioCapturer_Start(rec.capturer) != AUDIOSTREAM_SUCCESS) return "the microphone could not start";
  return "";
}

// ---- N-API --------------------------------------------------------------------------------------

napi_value result_of(napi_env env, int32_t value) {
  napi_value out = nullptr;
  napi_create_int32(env, value, &out);
  return out;
}

std::optional<double> number_of(napi_env env, napi_value value) {
  double out = 0;
  napi_valuetype type = napi_undefined;
  if (napi_typeof(env, value, &type) != napi_ok || type != napi_number || napi_get_value_double(env, value, &out) != napi_ok) {
    return std::nullopt;
  }
  return out;
}

std::optional<std::string> string_of(napi_env env, napi_value value) {
  size_t length = 0;
  napi_valuetype type = napi_undefined;
  if (napi_typeof(env, value, &type) != napi_ok || type != napi_string ||
      napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok || length > 4096) {
    return std::nullopt;
  }
  std::string out(length + 1, '\0');
  napi_get_value_string_utf8(env, value, out.data(), out.size(), &length);
  out.resize(length);
  return out;
}

napi_value RecorderStart(napi_env env, napi_callback_info info) {
  size_t argc = 8;
  napi_value args[8] = {};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 8) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  const auto id = number_of(env, args[0]);
  const auto duration = number_of(env, args[1]);
  const auto rate = number_of(env, args[2]);
  const auto channels = number_of(env, args[3]);
  const auto bit_rate = number_of(env, args[4]);
  const auto format = string_of(env, args[5]);
  const auto frame_bytes = number_of(env, args[6]);
  const auto directory = string_of(env, args[7]);
  if (!id || !duration || !rate || !channels || !bit_rate || !format || !frame_bytes || !directory) {
    return result_of(env, MIGO_ERROR_INVALID_ARGUMENT);
  }
  // A recording already under way stops first, with no STOP.
  std::shared_ptr<Recording> previous;
  {
    const std::lock_guard<std::mutex> lock(g_mutex);
    previous = g_current;
  }
  if (previous) finish(previous, false);

  auto rec = std::make_shared<Recording>();
  rec->id = static_cast<uint32_t>(*id);
  rec->rate = static_cast<int>(*rate);
  rec->channels = static_cast<int>(*channels);
  rec->bit_rate = static_cast<int>(*bit_rate);
  rec->limit_frames = static_cast<uint64_t>(*duration) * static_cast<uint64_t>(rec->rate) / 1000ULL;
  rec->limit_ms = static_cast<uint64_t>(*duration);
  rec->frame_bytes = static_cast<size_t>(*frame_bytes);
  rec->format = *format == "pcm" ? Format::Pcm : *format == "wav" ? Format::Wav : *format == "mp3" ? Format::Mp3 : Format::Aac;
  std::string reason;
  if (rec->format == Format::Aac || rec->format == Format::Mp3) reason = open_encoder(*rec);
  const char *extension = rec->format == Format::Pcm ? "pcm" : rec->format == Format::Wav ? "wav"
                          : rec->format == Format::Mp3 ? "mp3" : "aac";
  rec->path = *directory + "/migo-recording-" + std::to_string(rec->id) + "-" +
              std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()) + "." + extension;
  if (reason.empty()) {
    rec->file = std::fopen(rec->path.c_str(), "wb");
    if (rec->file == nullptr) {
      reason = "there is no file to record into";
    } else if (rec->format == Format::Wav) {
      uint8_t header[44];
      wav_header(header, rec->rate, rec->channels, 0);
      std::fwrite(header, 1, 44, rec->file);
    }
  }
  {
    const std::lock_guard<std::mutex> lock(g_mutex);
    g_current = rec;
  }
  if (reason.empty()) reason = open_capturer(*rec);
  if (!reason.empty()) {
    finish(rec, false);
    post_error(rec->id, reason);
    return result_of(env, MIGO_OK);
  }
  post_plain(MIGO_RECORDER_EVENT_START, rec->id);
  std::thread(watch, std::weak_ptr<Recording>(rec)).detach();
  return result_of(env, MIGO_OK);
}

/* The recording `id` names, if it is the one under way. */
std::shared_ptr<Recording> current_of(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1] = {};
  if (napi_get_cb_info(env, info, &argc, args, nullptr, nullptr) != napi_ok || argc != 1) return nullptr;
  const auto id = number_of(env, args[0]);
  const std::lock_guard<std::mutex> lock(g_mutex);
  if (!id || !g_current || g_current->id != static_cast<uint32_t>(*id)) return nullptr;
  return g_current;
}

napi_value RecorderPause(napi_env env, napi_callback_info info) {
  const std::shared_ptr<Recording> rec = current_of(env, info);
  if (!rec) return result_of(env, MIGO_OK);  // a request in the wrong state is ignored
  {
    const std::lock_guard<std::recursive_mutex> lock(rec->mutex);
    if (rec->paused || rec->stopping) return result_of(env, MIGO_OK);
    rec->paused = true;
  }
  OH_AudioCapturer_Pause(rec->capturer);
  post_plain(MIGO_RECORDER_EVENT_PAUSE, rec->id);
  return result_of(env, MIGO_OK);
}

napi_value RecorderResume(napi_env env, napi_callback_info info) {
  const std::shared_ptr<Recording> rec = current_of(env, info);
  if (!rec) return result_of(env, MIGO_OK);
  {
    const std::lock_guard<std::recursive_mutex> lock(rec->mutex);
    if (!rec->paused || rec->stopping) return result_of(env, MIGO_OK);
    rec->paused = false;
  }
  OH_AudioCapturer_Start(rec->capturer);
  post_plain(MIGO_RECORDER_EVENT_RESUME, rec->id);
  return result_of(env, MIGO_OK);
}

napi_value RecorderStop(napi_env env, napi_callback_info info) {
  const std::shared_ptr<Recording> rec = current_of(env, info);
  if (rec) std::thread([rec] { finish(rec, true); }).detach();
  return result_of(env, MIGO_OK);
}

} // namespace

napi_status recorder_define(napi_env env, napi_value exports) {
  const napi_property_descriptor functions[] = {
      {"recorderStart", nullptr, RecorderStart, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"recorderPause", nullptr, RecorderPause, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"recorderResume", nullptr, RecorderResume, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"recorderStop", nullptr, RecorderStop, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  return napi_define_properties(env, exports, sizeof functions / sizeof functions[0], functions);
}

void recorder_abandon() {
  std::shared_ptr<Recording> rec;
  {
    const std::lock_guard<std::mutex> lock(g_mutex);
    rec = g_current;
  }
  if (rec) finish(rec, false);
}

} // namespace migo_ohos
