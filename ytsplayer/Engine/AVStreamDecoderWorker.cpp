// AVStreamDecoderWorker.cpp
// ytsplayer
//
// Background callback-backed AudioFileOpenWithCallbacks + ExtAudioFileWrapAudioFileID
// worker for progressive HTTP streaming of stereo Apple-supported audio formats.

#include "AVStreamDecoderWorker.h"
#include "LockFreeRingBuffer.h"

#include <AudioToolbox/AudioToolbox.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <stdlib.h>
#include <unistd.h>
#include <stdatomic.h>

// Fast-start time-based prebuffer: ~0.5s for instant start, ~1.5s on rebuffer after underrun.
#define AV_STREAM_UNDERRUN_FRAMES 4096

static size_t av_stream_prebuffer_frames(const AudioEngineContext *ctx, bool isRebuffer) {
    uint32_t sr = ctx->sampleRate > 0 ? ctx->sampleRate : 44100;
    size_t target = isRebuffer ? static_cast<size_t>(sr) + static_cast<size_t>(sr / 2) : static_cast<size_t>(sr / 2);
    size_t minFrames = 8192;
    size_t maxFrames = isRebuffer ? 196608 : 65536;
    if (ctx->ringBuffer && maxFrames > ctx->ringBuffer->capacityFrames / 2) {
        maxFrames = ctx->ringBuffer->capacityFrames / 2;
    }
    if (target < minFrames) target = minFrames;
    if (target > maxFrames) target = maxFrames;
    return target;
}

struct AVStreamDecoderWorker {
    AudioEngineContext      *ctx = nullptr;
    AudioFileID              audioFileID = nullptr;
    ExtAudioFileRef          extAudioFile = nullptr;
    uint64_t                 totalLength = 0;
    CloudStreamReadCallback  readCallback = nullptr;
    void                    *callbackContext = nullptr;
    dispatch_queue_t         queue = nullptr;
    _Atomic bool             shouldStop;
    _Atomic bool             isReady;
    _Atomic bool             hasEverStarted;
    _Atomic bool             seekPending;
    _Atomic uint64_t         seekTarget;
    uint32_t                 channels = 2;
    uint32_t                 sampleRate = 44100;
};

static OSStatus av_stream_read_proc(
    void   *inClientData,
    SInt64  inPosition,
    UInt32  requestCount,
    void   *buffer,
    UInt32 *actualCount
) {
    AVStreamDecoderWorker *w = static_cast<AVStreamDecoderWorker *>(inClientData);
    if (!w || !actualCount) return kAudioFileUnspecifiedError;
    *actualCount = 0;

    if (atomic_load_explicit(&w->shouldStop, memory_order_relaxed)) {
        return kAudioFileEndOfFileError;
    }
    if (inPosition < 0) return kAudioFileInvalidFileError;
    uint64_t pos = static_cast<uint64_t>(inPosition);
    if (w->totalLength > 0 && pos >= w->totalLength) {
        return kAudioFileEndOfFileError;
    }

    size_t toRead = static_cast<size_t>(requestCount);
    if (w->totalLength > 0 && pos + toRead > w->totalLength) {
        toRead = static_cast<size_t>(w->totalLength - pos);
    }
    if (toRead == 0) {
        return kAudioFileEndOfFileError;
    }

    uint8_t *dst = static_cast<uint8_t *>(buffer);
    size_t totalCopied = 0;
    while (totalCopied < toRead) {
        if (atomic_load_explicit(&w->shouldStop, memory_order_relaxed)) {
            *actualCount = static_cast<UInt32>(totalCopied);
            return kAudioFileEndOfFileError;
        }
        int64_t n = w->readCallback(w->callbackContext, pos + totalCopied, toRead - totalCopied, dst + totalCopied);
        if (n < 0) {
            *actualCount = static_cast<UInt32>(totalCopied);
            return kAudioFileUnspecifiedError;
        }
        if (n == 0) {
            break;
        }
        totalCopied += static_cast<size_t>(n);
    }
    *actualCount = static_cast<UInt32>(totalCopied);
    if (totalCopied == 0 || (totalCopied < requestCount && w->totalLength > 0 && pos + totalCopied >= w->totalLength)) {
        return kAudioFileEndOfFileError;
    }
    return (totalCopied < requestCount) ? kAudioFileEndOfFileError : noErr;
}

static SInt64 av_stream_get_size_proc(void *inClientData) {
    AVStreamDecoderWorker *w = static_cast<AVStreamDecoderWorker *>(inClientData);
    return w ? static_cast<SInt64>(w->totalLength) : 0;
}

extern "C" AVStreamDecoderWorker *AVStreamDecoder_Create(
    uint64_t                 totalLength,
    uint32_t                 fileTypeHint,
    CloudStreamReadCallback  readCallback,
    void                    *callbackContext,
    AudioEngineContext      *ctx
) {
    if (!readCallback || !ctx || totalLength == 0) return nullptr;

    AVStreamDecoderWorker *w = new AVStreamDecoderWorker();
    w->ctx = ctx;
    w->totalLength = totalLength;
    w->readCallback = readCallback;
    w->callbackContext = callbackContext;
    atomic_init(&w->shouldStop, false);
    atomic_init(&w->isReady, false);
    atomic_init(&w->hasEverStarted, false);
    atomic_init(&w->seekPending, false);
    atomic_init(&w->seekTarget, uint64_t(0));

    OSStatus status = AudioFileOpenWithCallbacks(
        w,
        av_stream_read_proc,
        nullptr,
        av_stream_get_size_proc,
        nullptr,
        static_cast<AudioFileTypeID>(fileTypeHint),
        &w->audioFileID
    );
    if (status != noErr || !w->audioFileID) {
        delete w;
        return nullptr;
    }

    status = ExtAudioFileWrapAudioFileID(w->audioFileID, false, &w->extAudioFile);
    if (status != noErr || !w->extAudioFile) {
        AudioFileClose(w->audioFileID);
        delete w;
        return nullptr;
    }

    AudioStreamBasicDescription inputFormat = {};
    UInt32 propSize = sizeof(inputFormat);
    ExtAudioFileGetProperty(w->extAudioFile, kExtAudioFileProperty_FileDataFormat, &propSize, &inputFormat);
    if (inputFormat.mChannelsPerFrame == 0 || inputFormat.mSampleRate <= 0) {
        ExtAudioFileDispose(w->extAudioFile);
        AudioFileClose(w->audioFileID);
        delete w;
        return nullptr;
    }

    AudioStreamBasicDescription clientFormat = {};
    clientFormat.mSampleRate = inputFormat.mSampleRate;
    clientFormat.mFormatID = kAudioFormatLinearPCM;
    clientFormat.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    clientFormat.mFramesPerPacket = 1;
    clientFormat.mChannelsPerFrame = inputFormat.mChannelsPerFrame;
    clientFormat.mBytesPerFrame = clientFormat.mChannelsPerFrame * sizeof(float);
    clientFormat.mBytesPerPacket = clientFormat.mBytesPerFrame;
    clientFormat.mBitsPerChannel = 32;

    status = ExtAudioFileSetProperty(
        w->extAudioFile,
        kExtAudioFileProperty_ClientDataFormat,
        sizeof(clientFormat),
        &clientFormat
    );
    if (status != noErr) {
        ExtAudioFileDispose(w->extAudioFile);
        AudioFileClose(w->audioFileID);
        delete w;
        return nullptr;
    }

    w->channels = inputFormat.mChannelsPerFrame;
    w->sampleRate = static_cast<uint32_t>(inputFormat.mSampleRate);
    w->queue = dispatch_queue_create("com.ytsplayer.av-stream-decoder", DISPATCH_QUEUE_SERIAL);

    ctx->channels = w->channels;
    ctx->sampleRate = w->sampleRate;
    ctx->bitDepth = inputFormat.mBitsPerChannel > 0 ? inputFormat.mBitsPerChannel : 24;

    SInt64 totalFrames = 0;
    propSize = sizeof(totalFrames);
    ExtAudioFileGetProperty(w->extAudioFile, kExtAudioFileProperty_FileLengthFrames, &propSize, &totalFrames);
    if (totalFrames <= 0) {
        UInt64 packetCount = 0;
        UInt32 pcSize = sizeof(packetCount);
        if (AudioFileGetProperty(w->audioFileID, kAudioFilePropertyAudioDataPacketCount, &pcSize, &packetCount) == noErr && packetCount > 0) {
            UInt32 fpp = inputFormat.mFramesPerPacket > 0 ? inputFormat.mFramesPerPacket : 1;
            totalFrames = static_cast<SInt64>(packetCount * fpp);
        }
    }
    if (totalFrames <= 0) {
        fprintf(stderr, "[ytsplayer] AVStreamDecoder_Create: totalFrames=0 (sampleRate=%.0f ch=%u len=%llu)\n",
                inputFormat.mSampleRate, inputFormat.mChannelsPerFrame, (unsigned long long)totalLength);
    }
    atomic_store_explicit(&ctx->totalFrames, totalFrames > 0 ? static_cast<uint64_t>(totalFrames) : 0, memory_order_release);

    return w;
}

extern "C" void AVStreamDecoder_Start(AVStreamDecoderWorker *worker) {
    if (!worker) return;
    AVStreamDecoderWorker *w = worker;

    RingBuffer_Reset(w->ctx->ringBuffer);
    atomic_store_explicit(&w->ctx->currentFramePosition, 0, memory_order_seq_cst);
    atomic_store_explicit(&w->ctx->isPlaying, false, memory_order_seq_cst);
    atomic_store_explicit(&w->isReady, false, memory_order_relaxed);
    atomic_store_explicit(&w->hasEverStarted, false, memory_order_relaxed);
    atomic_store_explicit(&w->shouldStop, false, memory_order_relaxed);
    atomic_store_explicit(&w->seekPending, false, memory_order_relaxed);

    dispatch_async(w->queue, ^{
        const uint32_t bufferFrames = 4096;
        float *buffer = static_cast<float *>(malloc(bufferFrames * w->channels * sizeof(float)));
        if (!buffer) return;

        while (!atomic_load_explicit(&w->shouldStop, memory_order_relaxed)) {
            if (atomic_exchange_explicit(&w->seekPending, false, memory_order_acquire)) {
                uint64_t target = atomic_load_explicit(&w->seekTarget, memory_order_acquire);
                ExtAudioFileSeek(w->extAudioFile, static_cast<SInt64>(target));
            }

            AudioBufferList bufferList;
            bufferList.mNumberBuffers = 1;
            bufferList.mBuffers[0].mNumberChannels = w->channels;
            bufferList.mBuffers[0].mDataByteSize = bufferFrames * w->channels * sizeof(float);
            bufferList.mBuffers[0].mData = buffer;

            UInt32 framesToRead = bufferFrames;
            OSStatus status = ExtAudioFileRead(w->extAudioFile, &framesToRead, &bufferList);
            if (status != noErr || framesToRead == 0) {
                if (status != noErr) {
                    fprintf(stderr, "[ytsplayer] AVStreamDecoder ExtAudioFileRead status=%d frames=%u\n", (int)status, (unsigned)framesToRead);
                }
                if (!atomic_load_explicit(&w->isReady, memory_order_relaxed) &&
                    RingBuffer_AvailableToRead(w->ctx->ringBuffer) > 0 &&
                    !atomic_load_explicit(&w->shouldStop, memory_order_relaxed)) {
                    atomic_store_explicit(&w->isReady, true, memory_order_release);
                    atomic_store_explicit(&w->ctx->isPlaying, true, memory_order_release);
                }
                break;
            }

            uint32_t ratio = w->ctx->downsampleRatio;
            if (ratio < 1) ratio = 1;

            size_t outFrames = framesToRead / ratio;
            if (outFrames == 0) continue;

            float *outBuffer = static_cast<float *>(malloc(outFrames * 2 * sizeof(float)));
            if (!outBuffer) break;

            for (size_t i = 0; i < outFrames; i++) {
                size_t inIndex = i * ratio;
                if (w->channels >= 2) {
                    outBuffer[i * 2]     = buffer[inIndex * w->channels];
                    outBuffer[i * 2 + 1] = buffer[inIndex * w->channels + 1];
                } else {
                    float sample = buffer[inIndex];
                    outBuffer[i * 2]     = sample;
                    outBuffer[i * 2 + 1] = sample;
                }
            }

            size_t written = 0;
            while (written < outFrames) {
                if (atomic_load_explicit(&w->shouldStop, memory_order_relaxed) ||
                    atomic_load_explicit(&w->seekPending, memory_order_relaxed)) {
                    break;
                }
                size_t n = RingBuffer_Write(w->ctx->ringBuffer, outBuffer + written * 2, outFrames - written);
                written += n;
                if (written < outFrames) {
                    usleep(1000);
                }
            }
            free(outBuffer);

            size_t available = RingBuffer_AvailableToRead(w->ctx->ringBuffer);
            bool isRebuffer = atomic_load_explicit(&w->hasEverStarted, memory_order_relaxed);
            size_t prebufferTarget = av_stream_prebuffer_frames(w->ctx, isRebuffer);

            if (atomic_load_explicit(&w->isReady, memory_order_relaxed)) {
                if (available < AV_STREAM_UNDERRUN_FRAMES) {
                    atomic_store_explicit(&w->isReady, false, memory_order_release);
                    atomic_store_explicit(&w->ctx->isPlaying, false, memory_order_release);
                }
            } else {
                if (available >= prebufferTarget) {
                    atomic_store_explicit(&w->isReady, true, memory_order_release);
                    atomic_store_explicit(&w->hasEverStarted, true, memory_order_relaxed);
                    atomic_store_explicit(&w->ctx->isPlaying, true, memory_order_release);
                }
            }
        }
        free(buffer);
    });
}

extern "C" void AVStreamDecoder_Stop(AVStreamDecoderWorker *worker) {
    if (!worker) return;
    atomic_store_explicit(&worker->shouldStop, true, memory_order_release);
    dispatch_sync(worker->queue, ^{ /* drain */ });
    atomic_store_explicit(&worker->ctx->isPlaying, false, memory_order_release);
}

extern "C" void AVStreamDecoder_Destroy(AVStreamDecoderWorker *worker) {
    if (!worker) return;
    if (worker->extAudioFile) {
        ExtAudioFileDispose(worker->extAudioFile);
        worker->extAudioFile = nullptr;
    }
    if (worker->audioFileID) {
        AudioFileClose(worker->audioFileID);
        worker->audioFileID = nullptr;
    }
    if (worker->queue) {
        dispatch_release(worker->queue);
        worker->queue = nullptr;
    }
    delete worker;
}

extern "C" bool AVStreamDecoder_Seek(AVStreamDecoderWorker *worker, uint64_t targetFrame) {
    if (!worker) return false;
    atomic_store_explicit(&worker->ctx->isPlaying, false, memory_order_release);
    RingBuffer_Reset(worker->ctx->ringBuffer);
    atomic_store_explicit(&worker->ctx->currentFramePosition, targetFrame, memory_order_release);
    atomic_store_explicit(&worker->isReady, false, memory_order_relaxed);
    atomic_store_explicit(&worker->seekTarget, targetFrame, memory_order_release);
    atomic_store_explicit(&worker->seekPending, true, memory_order_release);
    return true;
}
