// SpatialAudioEngine.swift
// ytsplayer
//
// Coordinates multichannel playback end-to-end without touching the bit-perfect stereo C engine:
//   MultichannelDecoder -> MultichannelRingBuffer -> SpatialDownmix (.off)
//                                                 -> SpatialMixerRenderer (.default / .movie)
//                                                 -> SpatialOutputAU (bound to explicit deviceID)
//
// Live A/B switching between .off / .default / .movie and 0 dB / +6 dB trim uses a smooth ~15 ms
// gain ramp inside the real-time callback with zero heap allocations and zero locks.

import AudioToolbox
import CoreAudio
import Foundation

// MARK: - Real-Time Render Context (Pure C/POD Layout, Zero ARC on Audio Thread)

private struct SpatialRenderContext {
    var ringBuffer: UnsafeMutablePointer<MultichannelRingBuffer>
    var mixer: SpatialMixerRendererRef?
    var sync: SpatialRenderSyncRef

    var channelCount: UInt32
    var inputSampleRate: Double
    var outputSampleRate: Double
    var maxFramesPerSlice: UInt32
    var rampFrames: Int
    var isDiscreteSurround: Bool

    // Pre-allocated planar scratch buffers (allocated on load, freed on stop/deinit).
    var mcScratchStorage: UnsafeMutablePointer<Float>
    var mcScratchPtrs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    var mcScratchConstPtrs: UnsafeMutablePointer<UnsafePointer<Float>?>

    // Pre-allocated linear resampling state for .off downmix when inputSR != outputSR.
    var resamplePrevFrame: UnsafeMutablePointer<Float>
    var resampleCurrFrame: UnsafeMutablePointer<Float>
    var resampleOutStorage: UnsafeMutablePointer<Float>
    var resampleOutConstPtrs: UnsafeMutablePointer<UnsafePointer<Float>?>

    // Render-thread-owned state (only mutated by main thread while outputAU is stopped/quiesced).
    var currentModeGain: Float = 0.0
    var currentGainTrim: Float = 1.0
    var currentMasterGain: Float = 1.0
    var resamplePhase: Double = 0.0
    var resampleHasPrev: Bool = false
    var resampleHasCurr: Bool = false
    var resampleInCount: Int = 0
    var resampleInIndex: Int = 0

    static func allocate(
        ringBuffer: UnsafeMutablePointer<MultichannelRingBuffer>,
        mixer: SpatialMixerRendererRef?,
        sync: SpatialRenderSyncRef,
        channelCount: UInt32,
        inputSampleRate: Double,
        outputSampleRate: Double,
        maxFramesPerSlice: UInt32,
        initialGainTrim: Float,
        initialMasterGain: Float,
        isDiscreteSurround: Bool = false
    ) -> UnsafeMutablePointer<SpatialRenderContext> {
        let maxCh = Int(MAX_MC_CHANNELS)
        let frames = max(1, Int(maxFramesPerSlice))
        let totalScratch = maxCh * frames

        let mcStorage = UnsafeMutablePointer<Float>.allocate(capacity: totalScratch)
        mcStorage.initialize(repeating: 0.0, count: totalScratch)

        let mcPtrs = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: maxCh)
        let mcConstPtrs = UnsafeMutablePointer<UnsafePointer<Float>?>.allocate(capacity: maxCh)
        for ch in 0..<maxCh {
            let ptr = mcStorage.advanced(by: ch * frames)
            mcPtrs[ch] = ptr
            mcConstPtrs[ch] = UnsafePointer(ptr)
        }

        let resPrev = UnsafeMutablePointer<Float>.allocate(capacity: maxCh)
        resPrev.initialize(repeating: 0.0, count: maxCh)
        let resCurr = UnsafeMutablePointer<Float>.allocate(capacity: maxCh)
        resCurr.initialize(repeating: 0.0, count: maxCh)

        let resOutStorage = UnsafeMutablePointer<Float>.allocate(capacity: totalScratch)
        resOutStorage.initialize(repeating: 0.0, count: totalScratch)
        let resOutConstPtrs = UnsafeMutablePointer<UnsafePointer<Float>?>.allocate(capacity: maxCh)
        for ch in 0..<maxCh {
            resOutConstPtrs[ch] = UnsafePointer(resOutStorage.advanced(by: ch * frames))
        }

        let ptr = UnsafeMutablePointer<SpatialRenderContext>.allocate(capacity: 1)
        ptr.initialize(to: SpatialRenderContext(
            ringBuffer: ringBuffer,
            mixer: mixer,
            sync: sync,
            channelCount: channelCount,
            inputSampleRate: inputSampleRate,
            outputSampleRate: outputSampleRate,
            maxFramesPerSlice: UInt32(frames),
            rampFrames: max(1, Int(0.015 * max(outputSampleRate, 8000.0))),
            isDiscreteSurround: isDiscreteSurround,
            mcScratchStorage: mcStorage,
            mcScratchPtrs: mcPtrs,
            mcScratchConstPtrs: mcConstPtrs,
            resamplePrevFrame: resPrev,
            resampleCurrFrame: resCurr,
            resampleOutStorage: resOutStorage,
            resampleOutConstPtrs: resOutConstPtrs,
            currentModeGain: 0.0,
            currentGainTrim: initialGainTrim,
            currentMasterGain: initialMasterGain,
            resamplePhase: 0.0,
            resampleHasPrev: false,
            resampleHasCurr: false,
            resampleInCount: 0,
            resampleInIndex: 0
        ))
        return ptr
    }

    static func deallocate(_ ptr: UnsafeMutablePointer<SpatialRenderContext>) {
        let maxCh = Int(MAX_MC_CHANNELS)
        let frames = Int(ptr.pointee.maxFramesPerSlice)
        let totalScratch = maxCh * frames

        ptr.pointee.mcScratchStorage.deinitialize(count: totalScratch)
        ptr.pointee.mcScratchStorage.deallocate()
        ptr.pointee.mcScratchPtrs.deallocate()
        ptr.pointee.mcScratchConstPtrs.deallocate()

        ptr.pointee.resamplePrevFrame.deinitialize(count: maxCh)
        ptr.pointee.resamplePrevFrame.deallocate()
        ptr.pointee.resampleCurrFrame.deinitialize(count: maxCh)
        ptr.pointee.resampleCurrFrame.deallocate()
        ptr.pointee.resampleOutStorage.deinitialize(count: totalScratch)
        ptr.pointee.resampleOutStorage.deallocate()
        ptr.pointee.resampleOutConstPtrs.deallocate()

        ptr.deinitialize(count: 1)
        ptr.deallocate()
    }

    mutating func resetResampler() {
        resamplePhase = 0.0
        resampleHasPrev = false
        resampleHasCurr = false
        resampleInCount = 0
        resampleInIndex = 0
        let maxCh = Int(MAX_MC_CHANNELS)
        memset(resamplePrevFrame, 0, maxCh * MemoryLayout<Float>.size)
        memset(resampleCurrFrame, 0, maxCh * MemoryLayout<Float>.size)
    }
}

// MARK: - Real-Time Callbacks (Zero Heap Allocations, Zero Locks)

private let spatialMixerPullCallback: SpatialMixerPullCallback = { userData, channelBuffers, channelCount, frameCount in
    guard let userData = userData, frameCount > 0, channelCount > 0 else { return 0 }
    let ctx = userData.assumingMemoryBound(to: SpatialRenderContext.self)

    // Convert non-null channel pointers expected by MCRingBuffer_Read.
    // Note: SpatialMixerRenderer guarantees all channelBuffers[0..<channelCount] are non-null
    // and zero-initialized before calling this callback.
    let pulled = channelBuffers.withMemoryRebound(
        to: UnsafeMutablePointer<Float>?.self,
        capacity: Int(channelCount)
    ) { optPtrs in
        MCRingBuffer_Read(
            ctx.pointee.ringBuffer,
            optPtrs,
            channelCount,
            Int(frameCount)
        )
    }

    if pulled > 0 {
        SpatialRenderSync_AddConsumedFrames(ctx.pointee.sync, UInt64(pulled))
        SpatialRenderSync_SetLastPullWasEmpty(ctx.pointee.sync, false)
    } else {
        SpatialRenderSync_SetLastPullWasEmpty(ctx.pointee.sync, true)
    }
    return UInt32(pulled)
}

/// Pulls `outputFrames` planar frames into `resampleOutStorage` when inputSR != outputSR
/// in `.off` downmix mode using linear interpolation with zero heap allocations.
private func fillResampledDownmixInput(
    ctx: UnsafeMutablePointer<SpatialRenderContext>,
    outputFrames: Int
) -> Int {
    let chCount = Int(min(ctx.pointee.channelCount, UInt32(MAX_MC_CHANNELS)))
    let maxSlice = Int(ctx.pointee.maxFramesPerSlice)
    let ratio = ctx.pointee.inputSampleRate / ctx.pointee.outputSampleRate
    let rb = ctx.pointee.ringBuffer
    let mcPtrs = ctx.pointee.mcScratchPtrs
    let prev = ctx.pointee.resamplePrevFrame
    let curr = ctx.pointee.resampleCurrFrame
    let outBase = ctx.pointee.resampleOutStorage

    var produced = 0
    var totalPulledInput = 0

    func readNextInputFrame() -> Bool {
        if ctx.pointee.resampleInIndex >= ctx.pointee.resampleInCount {
            let optPtrs = UnsafeMutableRawPointer(mcPtrs).assumingMemoryBound(to: UnsafeMutablePointer<Float>?.self)
            let n = MCRingBuffer_Read(rb, optPtrs, UInt32(chCount), maxSlice)
            if n <= 0 {
                return false
            }
            ctx.pointee.resampleInCount = n
            ctx.pointee.resampleInIndex = 0
            totalPulledInput += n
        }
        let idx = ctx.pointee.resampleInIndex
        ctx.pointee.resampleInIndex += 1
        for ch in 0..<chCount {
            prev[ch] = curr[ch]
            curr[ch] = mcPtrs[ch][idx]
        }
        return true
    }

    if !ctx.pointee.resampleHasPrev {
        guard readNextInputFrame() else {
            SpatialRenderSync_SetLastPullWasEmpty(ctx.pointee.sync, true)
            return 0
        }
        for ch in 0..<chCount {
            prev[ch] = curr[ch]
        }
        ctx.pointee.resampleHasPrev = true
    }
    if !ctx.pointee.resampleHasCurr {
        guard readNextInputFrame() else {
            SpatialRenderSync_SetLastPullWasEmpty(ctx.pointee.sync, totalPulledInput == 0)
            if totalPulledInput > 0 {
                SpatialRenderSync_AddConsumedFrames(ctx.pointee.sync, UInt64(totalPulledInput))
            }
            return 0
        }
        ctx.pointee.resampleHasCurr = true
    }

    while produced < outputFrames {
        while ctx.pointee.resamplePhase >= 1.0 {
            ctx.pointee.resamplePhase -= 1.0
            guard readNextInputFrame() else {
                // Zero-fill remaining frames on underrun/EOF.
                for ch in 0..<chCount {
                    let dst = outBase.advanced(by: ch * maxSlice + produced)
                    memset(dst, 0, (outputFrames - produced) * MemoryLayout<Float>.size)
                }
                if totalPulledInput > 0 {
                    SpatialRenderSync_AddConsumedFrames(ctx.pointee.sync, UInt64(totalPulledInput))
                    SpatialRenderSync_SetLastPullWasEmpty(ctx.pointee.sync, false)
                } else {
                    SpatialRenderSync_SetLastPullWasEmpty(ctx.pointee.sync, true)
                }
                return produced
            }
        }
        let frac = Float(ctx.pointee.resamplePhase)
        let invFrac = 1.0 - frac
        for ch in 0..<chCount {
            outBase[ch * maxSlice + produced] = prev[ch] * invFrac + curr[ch] * frac
        }
        produced += 1
        ctx.pointee.resamplePhase += ratio
    }

    if totalPulledInput > 0 {
        SpatialRenderSync_AddConsumedFrames(ctx.pointee.sync, UInt64(totalPulledInput))
    }
    SpatialRenderSync_SetLastPullWasEmpty(ctx.pointee.sync, false)
    return produced
}

private let spatialOutputRenderCallback: AURenderCallback = { inRefCon, ioActionFlags, _, _, inNumberFrames, ioData in
    guard let ioData = ioData else { return noErr }
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    let frameCount = Int(inNumberFrames)

    func zeroOutputAndReturnSilence() -> OSStatus {
        for i in 0..<abl.count {
            if let data = abl[i].mData, frameCount > 0 {
                memset(data, 0, frameCount * MemoryLayout<Float>.size)
            }
            abl[i].mDataByteSize = UInt32(frameCount * MemoryLayout<Float>.size)
        }
        ioActionFlags.pointee.insert(.unitRenderAction_OutputIsSilence)
        return noErr
    }

    guard abl.count >= 2,
          let leftRaw = abl[0].mData,
          let rightRaw = abl[1].mData,
          frameCount > 0 else {
        return zeroOutputAndReturnSilence()
    }

    let ctx = inRefCon.assumingMemoryBound(to: SpatialRenderContext.self)
    let sync = ctx.pointee.sync

    SpatialRenderSync_SetInRender(sync, true)
    defer { SpatialRenderSync_SetInRender(sync, false) }

    // Discrete multichannel LPCM passthrough (no binaural mixer, no downmix).
    if ctx.pointee.isDiscreteSurround {
        let chCount = Int(min(ctx.pointee.channelCount, UInt32(MAX_MC_CHANNELS)))
        guard abl.count >= chCount else {
            return zeroOutputAndReturnSilence()
        }
        for ch in 0..<chCount {
            if abl[ch].mData == nil {
                return zeroOutputAndReturnSilence()
            }
            abl[ch].mDataByteSize = UInt32(frameCount * MemoryLayout<Float>.size)
        }

        let muted = SpatialRenderSync_IsMuted(sync)
        if muted && ctx.pointee.currentModeGain <= 0.00001 {
            ctx.pointee.currentModeGain = 0.0
            SpatialRenderSync_SetQuiesced(sync, true)
            return zeroOutputAndReturnSilence()
        }
        if !muted {
            SpatialRenderSync_SetQuiesced(sync, false)
        }

        let maxSlice = Int(ctx.pointee.maxFramesPerSlice)
        let rampStep = 1.0 / Float(max(1, ctx.pointee.rampFrames))
        let targetGainTrim = SpatialRenderSync_GetTargetGainTrim(sync)
        let targetMasterGain: Float = SpatialRenderSync_IsMasterMuted(sync)
            ? 0.0
            : SpatialRenderSync_GetTargetMasterVolume(sync)
        let needsResample = abs(ctx.pointee.inputSampleRate - ctx.pointee.outputSampleRate) > 1.0

        var offset = 0
        while offset < frameCount {
            let chunk = min(frameCount - offset, maxSlice)

            if muted && ctx.pointee.currentModeGain <= 0.00001 {
                ctx.pointee.currentModeGain = 0.0
                for ch in 0..<chCount {
                    let dst = abl[ch].mData!.assumingMemoryBound(to: Float.self).advanced(by: offset)
                    memset(dst, 0, chunk * MemoryLayout<Float>.size)
                }
                SpatialRenderSync_SetQuiesced(sync, true)
                offset += chunk
                continue
            }

            if needsResample {
                let resProduced = fillResampledDownmixInput(ctx: ctx, outputFrames: chunk)
                for ch in 0..<chCount {
                    let dst = abl[ch].mData!.assumingMemoryBound(to: Float.self).advanced(by: offset)
                    if resProduced > 0, let src = ctx.pointee.resampleOutConstPtrs[ch] {
                        memcpy(dst, src, chunk * MemoryLayout<Float>.size)
                    } else {
                        memset(dst, 0, chunk * MemoryLayout<Float>.size)
                    }
                }
            } else {
                let optPtrs = UnsafeMutableRawPointer(ctx.pointee.mcScratchPtrs)
                    .assumingMemoryBound(to: UnsafeMutablePointer<Float>?.self)
                let pulled = MCRingBuffer_Read(ctx.pointee.ringBuffer, optPtrs, UInt32(chCount), chunk)
                if pulled > 0 {
                    SpatialRenderSync_AddConsumedFrames(sync, UInt64(pulled))
                    SpatialRenderSync_SetLastPullWasEmpty(sync, false)
                    for ch in 0..<chCount {
                        let dst = abl[ch].mData!.assumingMemoryBound(to: Float.self).advanced(by: offset)
                        memcpy(dst, ctx.pointee.mcScratchPtrs[ch], pulled * MemoryLayout<Float>.size)
                        if pulled < chunk {
                            memset(dst.advanced(by: pulled), 0, (chunk - pulled) * MemoryLayout<Float>.size)
                        }
                    }
                } else {
                    SpatialRenderSync_SetLastPullWasEmpty(sync, true)
                    for ch in 0..<chCount {
                        let dst = abl[ch].mData!.assumingMemoryBound(to: Float.self).advanced(by: offset)
                        memset(dst, 0, chunk * MemoryLayout<Float>.size)
                    }
                }
            }

            var modeGain = ctx.pointee.currentModeGain
            var gainTrim = ctx.pointee.currentGainTrim
            var masterGain = ctx.pointee.currentMasterGain
            let modeTarget: Float = muted ? 0.0 : 1.0
            let invRamp = 1.0 / Float(max(1, ctx.pointee.rampFrames))
            let trimStep = max(rampStep, abs(targetGainTrim - gainTrim) * invRamp)
            let masterStep = max(rampStep, abs(targetMasterGain - masterGain) * invRamp)

            for i in 0..<chunk {
                if modeGain < modeTarget {
                    modeGain = min(modeTarget, modeGain + rampStep)
                } else if modeGain > modeTarget {
                    modeGain = max(modeTarget, modeGain - rampStep)
                }
                if gainTrim < targetGainTrim {
                    gainTrim = min(targetGainTrim, gainTrim + trimStep)
                } else if gainTrim > targetGainTrim {
                    gainTrim = max(targetGainTrim, gainTrim - trimStep)
                }
                if masterGain < targetMasterGain {
                    masterGain = min(targetMasterGain, masterGain + masterStep)
                } else if masterGain > targetMasterGain {
                    masterGain = max(targetMasterGain, masterGain - masterStep)
                }
                let totalGain = modeGain * gainTrim * masterGain
                for ch in 0..<chCount {
                    let dst = abl[ch].mData!.assumingMemoryBound(to: Float.self).advanced(by: offset)
                    dst[i] *= totalGain
                }
            }

            ctx.pointee.currentModeGain = modeGain
            ctx.pointee.currentGainTrim = gainTrim
            ctx.pointee.currentMasterGain = masterGain

            // Reuse exact C1-continuous soft peak safety limiter across channel pairs (6ch / 8ch are even).
            var ch = 0
            while ch + 1 < chCount {
                let p0 = abl[ch].mData!.assumingMemoryBound(to: Float.self).advanced(by: offset)
                let p1 = abl[ch + 1].mData!.assumingMemoryBound(to: Float.self).advanced(by: offset)
                SpatialDownmix_ApplyGainAndSafety(p0, p1, chunk, 1.0, true)
                ch += 2
            }

            if muted && modeGain <= 0.00001 {
                ctx.pointee.currentModeGain = 0.0
                SpatialRenderSync_SetQuiesced(sync, true)
            }

            offset += chunk
        }
        return noErr
    }

    let outLeftBase = leftRaw.assumingMemoryBound(to: Float.self)
    let outRightBase = rightRaw.assumingMemoryBound(to: Float.self)
    abl[0].mDataByteSize = UInt32(frameCount * MemoryLayout<Float>.size)
    abl[1].mDataByteSize = UInt32(frameCount * MemoryLayout<Float>.size)

    let muted = SpatialRenderSync_IsMuted(sync)
    if muted && ctx.pointee.currentModeGain <= 0.00001 {
        ctx.pointee.currentModeGain = 0.0
        SpatialRenderSync_SetQuiesced(sync, true)
        return zeroOutputAndReturnSilence()
    }

    if !muted {
        SpatialRenderSync_SetQuiesced(sync, false)
    }

    let maxSlice = Int(ctx.pointee.maxFramesPerSlice)
    let rampStep = 1.0 / Float(max(1, ctx.pointee.rampFrames))
    let targetGainTrim = SpatialRenderSync_GetTargetGainTrim(sync)
    let chCount = ctx.pointee.channelCount
    let needsResample = abs(ctx.pointee.inputSampleRate - ctx.pointee.outputSampleRate) > 1.0

    var offset = 0
    while offset < frameCount {
        let chunk = min(frameCount - offset, maxSlice)
        let outL = outLeftBase.advanced(by: offset)
        let outR = outRightBase.advanced(by: offset)

        var activeMode = SpatialRenderSync_GetActiveMode(sync)
        let targetMode = SpatialRenderSync_GetTargetMode(sync)
        let canUseSpatial = (ctx.pointee.mixer != nil)
        let effectiveTargetMode: Int32 = (targetMode == 1 && canUseSpatial) ? 1 : 0

        if !muted && activeMode != effectiveTargetMode && ctx.pointee.currentModeGain <= 0.00001 {
            ctx.pointee.currentModeGain = 0.0
            activeMode = effectiveTargetMode
            SpatialRenderSync_SetActiveMode(sync, activeMode)
            if activeMode == 0 {
                ctx.pointee.resetResampler()
            }
        }

        if muted && ctx.pointee.currentModeGain <= 0.00001 {
            ctx.pointee.currentModeGain = 0.0
            memset(outL, 0, chunk * MemoryLayout<Float>.size)
            memset(outR, 0, chunk * MemoryLayout<Float>.size)
            SpatialRenderSync_SetQuiesced(sync, true)
            offset += chunk
            continue
        }

        let isRampingDown = muted || (activeMode != effectiveTargetMode)

        if activeMode == 1, let mixer = ctx.pointee.mixer {
            let sampleTime = SpatialRenderSync_GetSampleTime(sync)
            let status = SpatialMixerRenderer_Render(mixer, UInt32(chunk), outL, outR, sampleTime)
            SpatialRenderSync_AddSampleTime(sync, UInt64(chunk))
            if status != 0 {
                memset(outL, 0, chunk * MemoryLayout<Float>.size)
                memset(outR, 0, chunk * MemoryLayout<Float>.size)
            }
        } else {
            if needsResample {
                let resProduced = fillResampledDownmixInput(ctx: ctx, outputFrames: chunk)
                if resProduced > 0 {
                    SpatialDownmix_Process(
                        ctx.pointee.resampleOutConstPtrs,
                        chCount,
                        outL,
                        outR,
                        chunk,
                        1.0,
                        false
                    )
                } else {
                    memset(outL, 0, chunk * MemoryLayout<Float>.size)
                    memset(outR, 0, chunk * MemoryLayout<Float>.size)
                }
            } else {
                let optPtrs = UnsafeMutableRawPointer(ctx.pointee.mcScratchPtrs)
                    .assumingMemoryBound(to: UnsafeMutablePointer<Float>?.self)
                let pulled = MCRingBuffer_Read(ctx.pointee.ringBuffer, optPtrs, chCount, chunk)
                if pulled > 0 {
                    SpatialRenderSync_AddConsumedFrames(sync, UInt64(pulled))
                    SpatialRenderSync_SetLastPullWasEmpty(sync, false)
                    if pulled < chunk {
                        for ch in 0..<Int(chCount) {
                            let tailPtr = ctx.pointee.mcScratchPtrs[ch].advanced(by: pulled)
                            memset(tailPtr, 0, (chunk - pulled) * MemoryLayout<Float>.size)
                        }
                    }
                    SpatialDownmix_Process(
                        ctx.pointee.mcScratchConstPtrs,
                        chCount,
                        outL,
                        outR,
                        chunk,
                        1.0,
                        false
                    )
                } else {
                    SpatialRenderSync_SetLastPullWasEmpty(sync, true)
                    memset(outL, 0, chunk * MemoryLayout<Float>.size)
                    memset(outR, 0, chunk * MemoryLayout<Float>.size)
                }
            }
        }

        // Smooth ~15 ms ramp for mode switches / mute quiesce, 0/+6 dB gain trim, and master volume/mute.
        var modeGain = ctx.pointee.currentModeGain
        var gainTrim = ctx.pointee.currentGainTrim
        var masterGain = ctx.pointee.currentMasterGain
        let modeTarget: Float = isRampingDown ? 0.0 : 1.0
        let targetMasterGain: Float = SpatialRenderSync_IsMasterMuted(sync)
            ? 0.0
            : SpatialRenderSync_GetTargetMasterVolume(sync)
        // Step size scales with delta so full trim/volume changes complete smoothly over ~15 ms.
        let invRamp = 1.0 / Float(max(1, ctx.pointee.rampFrames))
        let trimStep = max(rampStep, abs(targetGainTrim - gainTrim) * invRamp)
        let masterStep = max(rampStep, abs(targetMasterGain - masterGain) * invRamp)

        for i in 0..<chunk {
            if modeGain < modeTarget {
                modeGain = min(modeTarget, modeGain + rampStep)
            } else if modeGain > modeTarget {
                modeGain = max(modeTarget, modeGain - rampStep)
            }
            if gainTrim < targetGainTrim {
                gainTrim = min(targetGainTrim, gainTrim + trimStep)
            } else if gainTrim > targetGainTrim {
                gainTrim = max(targetGainTrim, gainTrim - trimStep)
            }
            if masterGain < targetMasterGain {
                masterGain = min(targetMasterGain, masterGain + masterStep)
            } else if masterGain > targetMasterGain {
                masterGain = max(targetMasterGain, masterGain - masterStep)
            }
            let totalGain = modeGain * gainTrim * masterGain
            outL[i] *= totalGain
            outR[i] *= totalGain
        }

        ctx.pointee.currentModeGain = modeGain
        ctx.pointee.currentGainTrim = gainTrim
        ctx.pointee.currentMasterGain = masterGain

        // Apply C1-continuous soft peak safety limiter (linear below 0.95, bounded [-1.0, 1.0]).
        SpatialDownmix_ApplyGainAndSafety(outL, outR, chunk, 1.0, true)

        if muted && modeGain <= 0.00001 {
            ctx.pointee.currentModeGain = 0.0
            SpatialRenderSync_SetQuiesced(sync, true)
        }

        offset += chunk
    }

    return noErr
}

// MARK: - SpatialAudioEngine

@MainActor
final class SpatialAudioEngine {

    // MARK: Public State

    private(set) var isPlaying: Bool = false
    private(set) var isLoaded: Bool = false
    private(set) var currentSampleRate: Int = 0
    private(set) var currentBitDepth: Int = 0
    private(set) var currentChannelCount: Int = 0
    private(set) var currentChannelLayoutTag: AudioChannelLayoutTag = kAudioChannelLayoutTag_Unknown
    private(set) var currentDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private(set) var outputSampleRate: Double = 48_000.0
    private(set) var detectedOutputType: AUSpatialMixerOutputType = .spatialMixerOutputType_Headphones
    private(set) var activePresetID: Int32 = -1
    private(set) var isDiscreteSurroundActive: Bool = false
    private(set) var masterVolume: Float = 1.0
    private(set) var isMasterMuted: Bool = false
    private(set) var didReachEOF: Bool = false
    private(set) var lastLoadError: String?

    var onPlaybackEnded: (() -> Void)?

    var hdmiDiscreteSurroundEnabled: Bool {
        didSet {
            defaults.set(hdmiDiscreteSurroundEnabled, forKey: SpatialAudioMode.hdmiDiscreteSurroundKey)
            if oldValue != hdmiDiscreteSurroundEnabled, isLoaded {
                updateOutputDevice(currentDeviceID)
            }
        }
    }

    var spatialMode: SpatialAudioMode {
        didSet {
            spatialMode.save(to: defaults)
            if oldValue != spatialMode {
                applySpatialModeTransition(to: spatialMode)
            }
        }
    }

    var gainTrim: SpatialGainTrim {
        didSet {
            gainTrim.save(to: defaults)
            if let sync = renderContext?.pointee.sync {
                SpatialRenderSync_SetTargetGainTrim(sync, gainTrim.linearGain)
            }
        }
    }

    var activePlaybackMode: AudioPlaybackMode {
        if isDiscreteSurroundActive {
            return .discreteSurround
        }
        if spatialMode == .off || renderContext?.pointee.mixer == nil {
            return .multichannelDownmix
        }
        return .spatialBinaural
    }

    var detectedOutputTypeLabel: String {
        SpatialOutputAU.outputTypeLabel(for: detectedOutputType)
    }

    var isUsingPersonalizedHRTF: Bool {
        guard let mixer = renderContext?.pointee.mixer else { return false }
        return SpatialMixerRenderer_IsUsingPersonalizedHRTF(mixer)
    }

    var latencySeconds: Double {
        var total = outputAU.outputLatencySeconds()
        if activePlaybackMode == .spatialBinaural, let mixer = renderContext?.pointee.mixer {
            total += SpatialMixerRenderer_GetLatencySeconds(mixer)
        }
        return total
    }

    var currentFrameValue: Int64 {
        guard let ctx = renderContext else { return 0 }
        let consumed = Int64(SpatialRenderSync_GetConsumedFrames(ctx.pointee.sync))
        let total = totalFramesValue
        let pos = seekBaseFrame + consumed
        return total > 0 ? min(pos, total) : pos
    }

    var totalFramesValue: Int64 {
        decoder?.totalFrames ?? 0
    }

    // MARK: Private Members

    private let defaults: UserDefaults
    private let outputAU: SpatialOutputAU
    private let maxFramesPerSlice: UInt32

    private var ringBuffer: UnsafeMutablePointer<MultichannelRingBuffer>?
    private var decoder: MultichannelDecoder?
    private var renderContext: UnsafeMutablePointer<SpatialRenderContext>?
    private var mixerOutputSampleRate: Double = 0.0

    private var seekBaseFrame: Int64 = 0
    private var transitionGeneration: UInt64 = 0
    private var eofMonitorTimer: Timer?

    // MARK: Lifecycle

    init(defaults: UserDefaults = .standard, maxFramesPerSlice: UInt32 = 4096) {
        self.defaults = defaults
        self.maxFramesPerSlice = maxFramesPerSlice > 0 ? maxFramesPerSlice : 4096
        self.outputAU = SpatialOutputAU(maxFramesPerSlice: self.maxFramesPerSlice)
        self.spatialMode = SpatialAudioMode.load(from: defaults)
        self.gainTrim = SpatialGainTrim.load(from: defaults)
        self.hdmiDiscreteSurroundEnabled = SpatialAudioMode.loadHDMIDiscreteSurround(from: defaults)
    }

    deinit {
        eofMonitorTimer?.invalidate()
        outputAU.dispose()
        decoder?.stop()
        if let ctx = renderContext {
            if let mixer = ctx.pointee.mixer {
                SpatialMixerRenderer_Destroy(mixer)
                ctx.pointee.mixer = nil
            }
            SpatialRenderSync_Destroy(ctx.pointee.sync)
            SpatialRenderContext.deallocate(ctx)
            renderContext = nil
        }
        if let rb = ringBuffer {
            MCRingBuffer_Destroy(rb)
            ringBuffer = nil
        }
    }

    // MARK: - Loading & Transport

    @discardableResult
    func loadTrack(
        filePath: String,
        deviceID: AudioObjectID,
        expectedSampleRate: Double = 0
    ) -> Bool {
        _ = expectedSampleRate
        stop()
        lastLoadError = nil

        guard deviceID != AudioObjectID(kAudioObjectUnknown) else {
            lastLoadError = "No valid CoreAudio output device selected for spatial playback."
            return false
        }

        let url = URL(fileURLWithPath: filePath)
        guard FileManager.default.fileExists(atPath: filePath) else {
            lastLoadError = "Audio file not found: \(url.lastPathComponent)"
            return false
        }

        guard let format = MultichannelDecoder.probeFormat(fileURL: url) else {
            lastLoadError = "Unable to probe multichannel audio format for \(url.lastPathComponent)."
            return false
        }

        guard format.channelCount > 2 else {
            lastLoadError = "Expected multichannel audio (> 2 channels), got \(format.channelCount)ch."
            return false
        }

        guard format.channelCount <= Int(MAX_MC_CHANNELS) else {
            lastLoadError = "Unsupported channel count: \(format.channelCount) (max \(Int(MAX_MC_CHANNELS)))."
            return false
        }

        // Power-of-two planar ring buffer (~5-10 s of audio, capped at ~12 MB).
        let capacityFrames = format.channelCount <= 6 ? 524_288 : 262_144
        guard let rb = MCRingBuffer_Create(capacityFrames, UInt32(format.channelCount)) else {
            lastLoadError = "Failed to allocate planar multichannel ring buffer."
            return false
        }

        guard let mcDecoder = MultichannelDecoder(fileURL: url, ringBuffer: rb) else {
            MCRingBuffer_Destroy(rb)
            lastLoadError = "Failed to initialize multichannel decoder for \(url.lastPathComponent)."
            return false
        }

        // Configure explicit CoreAudio output device first so mixer matches actual device sample rate.
        let outType = SpatialOutputAU.detectSpatialOutputType(for: deviceID)
        let targetPreset = SpatialOutputAU.factoryPresetID(for: spatialMode, outputType: outType)
        let devRate = SpatialOutputAU.queryOutputSampleRate(for: deviceID)
        let resolvedOutRate = devRate > 0 ? devRate : Double(mcDecoder.sampleRate)

        guard let sync = SpatialRenderSync_Create() else {
            mcDecoder.stop()
            MCRingBuffer_Destroy(rb)
            lastLoadError = "Failed to allocate spatial render sync state."
            return false
        }

        // Create AUSpatialMixer for supported layouts (6ch 5.1, 8ch 7.1, 12ch 7.1.4).
        // Unsupported counts (e.g., 3/4/5/7/10ch) fall back cleanly to ITU SpatialDownmix.
        var createStatus: Int32 = 0
        let mixer = SpatialMixerRenderer_Create(
            UInt32(mcDecoder.channelCount),
            Double(mcDecoder.sampleRate),
            resolvedOutRate,
            maxFramesPerSlice,
            outType.rawValue,
            targetPreset,
            &createStatus
        )
        if mixer == nil {
            activePresetID = -1
        } else {
            activePresetID = targetPreset
            mixerOutputSampleRate = resolvedOutRate
        }

        let initialModeInt: Int32 = (spatialMode != .off && mixer != nil) ? 1 : 0
        SpatialRenderSync_SetTargetMode(sync, initialModeInt)
        SpatialRenderSync_SetActiveMode(sync, initialModeInt)
        SpatialRenderSync_SetTargetGainTrim(sync, gainTrim.linearGain)
        SpatialRenderSync_SetTargetMasterVolume(sync, masterVolume)
        SpatialRenderSync_SetMasterMuted(sync, isMasterMuted)
        SpatialRenderSync_SetMuted(sync, false)
        SpatialRenderSync_SetQuiesced(sync, false)
        SpatialRenderSync_ResetConsumedFrames(sync)
        SpatialRenderSync_SetLastPullWasEmpty(sync, false)

        let ctx = SpatialRenderContext.allocate(
            ringBuffer: rb,
            mixer: mixer,
            sync: sync,
            channelCount: UInt32(mcDecoder.channelCount),
            inputSampleRate: Double(mcDecoder.sampleRate),
            outputSampleRate: resolvedOutRate,
            maxFramesPerSlice: maxFramesPerSlice,
            initialGainTrim: gainTrim.linearGain,
            initialMasterGain: isMasterMuted ? 0.0 : masterVolume,
            isDiscreteSurround: false
        )

        if let mixer = mixer {
            SpatialMixerRenderer_SetPullCallback(mixer, spatialMixerPullCallback, ctx)
        }

        let wantDiscrete = shouldUseDiscreteSurround(
            deviceID: deviceID,
            trackChannels: mcDecoder.channelCount,
            outputType: outType
        )
        var usedDiscrete = false
        if wantDiscrete {
            do {
                ctx.pointee.isDiscreteSurround = true
                try outputAU.configureDiscreteSurround(
                    deviceID: deviceID,
                    channelCount: mcDecoder.channelCount,
                    layoutTag: mcDecoder.channelLayoutTag,
                    renderCallback: spatialOutputRenderCallback,
                    refCon: ctx
                )
                usedDiscrete = true
            } catch {
                // Fall back gracefully to stereo AUSpatialMixer / downmix if driver rejects discrete layout.
                ctx.pointee.isDiscreteSurround = false
                usedDiscrete = false
            }
        }

        if !usedDiscrete {
            do {
                try outputAU.configure(
                    deviceID: deviceID,
                    renderCallback: spatialOutputRenderCallback,
                    refCon: ctx
                )
            } catch {
                if let mixer = mixer {
                    SpatialMixerRenderer_Destroy(mixer)
                }
                SpatialRenderSync_Destroy(sync)
                SpatialRenderContext.deallocate(ctx)
                mcDecoder.stop()
                MCRingBuffer_Destroy(rb)
                lastLoadError = error.localizedDescription
                return false
            }
        }
        isDiscreteSurroundActive = usedDiscrete

        // If AUHAL resolved a slightly different sample rate after binding, destroy old mixer FIRST
        // (avoids macOS AUSpatialMixer cross-instance preset state bleed) and rebuild cleanly.
        let actualOutRate = outputAU.outputSampleRate
        if let oldMixer = ctx.pointee.mixer, abs(actualOutRate - mixerOutputSampleRate) > 1.0 {
            SpatialMixerRenderer_Destroy(oldMixer)
            ctx.pointee.mixer = nil
            var rebuildStatus: Int32 = 0
            if let rebuilt = SpatialMixerRenderer_Create(
                UInt32(mcDecoder.channelCount),
                Double(mcDecoder.sampleRate),
                actualOutRate,
                maxFramesPerSlice,
                outType.rawValue,
                targetPreset,
                &rebuildStatus
            ) {
                SpatialMixerRenderer_SetPullCallback(rebuilt, spatialMixerPullCallback, ctx)
                ctx.pointee.mixer = rebuilt
                mixerOutputSampleRate = actualOutRate
            } else {
                activePresetID = -1
                mixerOutputSampleRate = 0.0
                lastLoadError = "Failed to rebuild AUSpatialMixer for output sample rate (OSStatus \(rebuildStatus))."
            }
        }
        ctx.pointee.outputSampleRate = actualOutRate
        ctx.pointee.rampFrames = max(1, Int(0.015 * max(actualOutRate, 8000.0)))

        ringBuffer = rb
        decoder = mcDecoder
        renderContext = ctx
        currentDeviceID = deviceID
        outputSampleRate = actualOutRate
        detectedOutputType = outType
        currentSampleRate = mcDecoder.sampleRate
        currentBitDepth = mcDecoder.bitDepth
        currentChannelCount = mcDecoder.channelCount
        currentChannelLayoutTag = mcDecoder.channelLayoutTag
        seekBaseFrame = 0
        didReachEOF = false
        isLoaded = true
        isPlaying = false

        mcDecoder.start()
        return true
    }

    func play() {
        guard isLoaded, let ctx = renderContext, let mcDecoder = decoder, let rb = ringBuffer else { return }
        if didReachEOF {
            guard seek(to: 0) else {
                lastLoadError = lastLoadError ?? "Failed to restart multichannel playback."
                isPlaying = false
                return
            }
        }

        didReachEOF = false
        ctx.pointee.currentModeGain = 0.0
        SpatialRenderSync_SetMuted(ctx.pointee.sync, false)
        SpatialRenderSync_SetQuiesced(ctx.pointee.sync, false)
        SpatialRenderSync_SetLastPullWasEmpty(ctx.pointee.sync, false)
        mcDecoder.start()

        // Brief bounded prefill (up to 0.5 s) before starting AUHAL to absorb bursty/network I/O.
        waitForPrefill(decoder: mcDecoder, ringBuffer: rb, maxWaitSeconds: 0.5)

        do {
            try outputAU.start()
            isPlaying = true
            startEOFMonitor()
        } catch {
            lastLoadError = error.localizedDescription
            isPlaying = false
        }
    }

    private func waitForPrefill(
        decoder: MultichannelDecoder,
        ringBuffer: UnsafeMutablePointer<MultichannelRingBuffer>,
        maxWaitSeconds: TimeInterval
    ) {
        let halfSecondFrames = Int(Double(max(decoder.sampleRate, 1)) * 0.5)
        let targetFrames: Int
        if decoder.totalFrames > 0 {
            targetFrames = min(halfSecondFrames, max(1, Int(decoder.totalFrames / 2)))
        } else {
            targetFrames = halfSecondFrames
        }

        let deadline = Date().addingTimeInterval(maxWaitSeconds)
        while MCRingBuffer_AvailableToRead(ringBuffer) < targetFrames
            && !decoder.isEOF
            && decoder.lastError == nil
            && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    func pause() {
        guard isPlaying else { return }
        stopEOFMonitor()
        if let sync = renderContext?.pointee.sync {
            SpatialRenderSync_SetMuted(sync, true)
        }
        outputAU.stop()
        if let ctx = renderContext {
            ctx.pointee.currentModeGain = 0.0
            SpatialRenderSync_SetQuiesced(ctx.pointee.sync, true)
        }
        isPlaying = false
    }

    func stop() {
        transitionGeneration &+= 1
        stopEOFMonitor()

        if let sync = renderContext?.pointee.sync {
            SpatialRenderSync_SetMuted(sync, true)
        }
        outputAU.dispose()
        decoder?.stop()
        decoder = nil

        if let ctx = renderContext {
            if let mixer = ctx.pointee.mixer {
                SpatialMixerRenderer_Destroy(mixer)
                ctx.pointee.mixer = nil
            }
            SpatialRenderSync_Destroy(ctx.pointee.sync)
            SpatialRenderContext.deallocate(ctx)
            renderContext = nil
        }
        if let rb = ringBuffer {
            MCRingBuffer_Destroy(rb)
            ringBuffer = nil
        }

        currentSampleRate = 0
        currentBitDepth = 0
        currentChannelCount = 0
        currentChannelLayoutTag = kAudioChannelLayoutTag_Unknown
        activePresetID = -1
        isDiscreteSurroundActive = false
        mixerOutputSampleRate = 0.0
        seekBaseFrame = 0
        didReachEOF = false
        isLoaded = false
        isPlaying = false
    }

    @discardableResult
    func seek(to frame: Int64) -> Bool {
        guard isLoaded, let ctx = renderContext, let mcDecoder = decoder else { return false }

        let total = mcDecoder.totalFrames
        let clamped = total > 0 ? max(0, min(frame, total)) : max(0, frame)
        let wasPlaying = isPlaying

        // Stop AUHAL briefly while seeking so ring buffer, resampler, and mixer reset cleanly.
        transitionGeneration &+= 1
        if wasPlaying {
            SpatialRenderSync_SetMuted(ctx.pointee.sync, true)
            outputAU.stop()
        }

        let ok = mcDecoder.seek(toFrame: clamped)
        if ok {
            seekBaseFrame = clamped
            SpatialRenderSync_ResetConsumedFrames(ctx.pointee.sync)
            SpatialRenderSync_SetLastPullWasEmpty(ctx.pointee.sync, false)
            ctx.pointee.resetResampler()
            ctx.pointee.currentModeGain = 0.0
            if let mixer = ctx.pointee.mixer {
                SpatialMixerRenderer_Reset(mixer)
            }
            didReachEOF = false
        }

        if wasPlaying {
            if ok, let rb = ringBuffer {
                waitForPrefill(decoder: mcDecoder, ringBuffer: rb, maxWaitSeconds: 0.25)
                SpatialRenderSync_ResetConsumedFrames(ctx.pointee.sync)
                SpatialRenderSync_SetLastPullWasEmpty(ctx.pointee.sync, false)
            }
            SpatialRenderSync_SetMuted(ctx.pointee.sync, false)
            SpatialRenderSync_SetQuiesced(ctx.pointee.sync, false)
            do {
                try outputAU.start()
                isPlaying = true
            } catch {
                lastLoadError = error.localizedDescription
                isPlaying = false
                stopEOFMonitor()
                return false
            }
        }
        return ok
    }

    // MARK: - Live Controls

    func setSpatialMode(_ mode: SpatialAudioMode) {
        spatialMode = mode
    }

    func setGainTrim(_ trim: SpatialGainTrim) {
        gainTrim = trim
    }

    func setVolume(_ linearGain: Float) {
        let clamped = linearGain.isFinite ? max(0.0, min(1.0, linearGain)) : 0.0
        masterVolume = clamped
        if let sync = renderContext?.pointee.sync {
            SpatialRenderSync_SetTargetMasterVolume(sync, clamped)
        }
    }

    func setMuted(_ muted: Bool) {
        isMasterMuted = muted
        if let sync = renderContext?.pointee.sync {
            SpatialRenderSync_SetMasterMuted(sync, muted)
        }
    }

    func updateOutputDevice(_ deviceID: AudioObjectID) {
        guard deviceID != AudioObjectID(kAudioObjectUnknown) else { return }

        let newOutType = SpatialOutputAU.detectSpatialOutputType(for: deviceID)
        let newPreset = SpatialOutputAU.factoryPresetID(for: spatialMode, outputType: newOutType)
        let queriedRate = SpatialOutputAU.queryOutputSampleRate(for: deviceID)

        currentDeviceID = deviceID
        detectedOutputType = newOutType
        if queriedRate > 0 {
            outputSampleRate = queriedRate
        }

        guard isLoaded, let ctx = renderContext else {
            activePresetID = newPreset
            return
        }

        transitionGeneration &+= 1
        let wasPlaying = isPlaying

        SpatialRenderSync_SetMuted(ctx.pointee.sync, true)
        outputAU.stop()

        let wantDiscrete = shouldUseDiscreteSurround(
            deviceID: deviceID,
            trackChannels: Int(ctx.pointee.channelCount),
            outputType: newOutType
        )
        var usedDiscrete = false
        if wantDiscrete {
            do {
                ctx.pointee.isDiscreteSurround = true
                try outputAU.configureDiscreteSurround(
                    deviceID: deviceID,
                    channelCount: Int(ctx.pointee.channelCount),
                    layoutTag: currentChannelLayoutTag,
                    renderCallback: spatialOutputRenderCallback,
                    refCon: ctx
                )
                usedDiscrete = true
            } catch {
                ctx.pointee.isDiscreteSurround = false
                usedDiscrete = false
            }
        }

        if !usedDiscrete {
            do {
                try outputAU.configure(
                    deviceID: deviceID,
                    renderCallback: spatialOutputRenderCallback,
                    refCon: ctx
                )
            } catch {
                lastLoadError = error.localizedDescription
                isPlaying = false
                stopEOFMonitor()
                return
            }
        }
        isDiscreteSurroundActive = usedDiscrete

        let actualOutRate = outputAU.outputSampleRate
        outputSampleRate = actualOutRate
        ctx.pointee.outputSampleRate = actualOutRate
        ctx.pointee.rampFrames = max(1, Int(0.015 * max(actualOutRate, 8000.0)))
        ctx.pointee.resetResampler()
        ctx.pointee.currentModeGain = 0.0

        if let oldMixer = ctx.pointee.mixer {
            if abs(actualOutRate - mixerOutputSampleRate) > 1.0 {
                // Dispose old mixer BEFORE creating new one to avoid macOS AUSpatialMixer cross-instance bleed.
                SpatialMixerRenderer_Destroy(oldMixer)
                ctx.pointee.mixer = nil
                var rebuildStatus: Int32 = 0
                if let rebuilt = SpatialMixerRenderer_Create(
                    ctx.pointee.channelCount,
                    ctx.pointee.inputSampleRate,
                    actualOutRate,
                    maxFramesPerSlice,
                    newOutType.rawValue,
                    newPreset,
                    &rebuildStatus
                ) {
                    SpatialMixerRenderer_SetPullCallback(rebuilt, spatialMixerPullCallback, ctx)
                    ctx.pointee.mixer = rebuilt
                    mixerOutputSampleRate = actualOutRate
                    activePresetID = newPreset
                } else {
                    mixerOutputSampleRate = 0.0
                    activePresetID = -1
                    lastLoadError = "Failed to reconfigure AUSpatialMixer for output device (OSStatus \(rebuildStatus))."
                }
            } else {
                let status = SpatialMixerRenderer_ApplyPresetAndOutputType(oldMixer, newPreset, newOutType.rawValue)
                if status == 0 {
                    activePresetID = newPreset
                } else {
                    lastLoadError = "Failed to apply AUSpatialMixer preset \(newPreset) (OSStatus \(status))."
                }
            }
        } else {
            activePresetID = -1
        }

        let desiredModeInt: Int32 = (spatialMode != .off && ctx.pointee.mixer != nil) ? 1 : 0
        SpatialRenderSync_SetTargetMode(ctx.pointee.sync, desiredModeInt)
        SpatialRenderSync_SetActiveMode(ctx.pointee.sync, desiredModeInt)

        if wasPlaying {
            SpatialRenderSync_SetMuted(ctx.pointee.sync, false)
            SpatialRenderSync_SetQuiesced(ctx.pointee.sync, false)
            do {
                try outputAU.start()
            } catch {
                lastLoadError = error.localizedDescription
                isPlaying = false
                stopEOFMonitor()
            }
        }
    }

    // MARK: - Smooth Live Mode Transition

    private func shouldUseDiscreteSurround(
        deviceID: AudioObjectID,
        trackChannels: Int,
        outputType: AUSpatialMixerOutputType
    ) -> Bool {
        guard hdmiDiscreteSurroundEnabled,
              trackChannels > 2,
              trackChannels == 6 || trackChannels == 8 else {
            return false
        }
        let outChannels = SpatialOutputAU.queryOutputChannelCount(for: deviceID)
        guard outChannels >= trackChannels else { return false }
        return outputType != .spatialMixerOutputType_Headphones
    }

    private func applySpatialModeTransition(to newMode: SpatialAudioMode) {
        guard let ctx = renderContext else { return }
        if isDiscreteSurroundActive {
            return
        }
        let sync = ctx.pointee.sync

        guard let mixer = ctx.pointee.mixer else {
            SpatialRenderSync_SetTargetMode(sync, 0)
            return
        }

        if newMode == .off {
            // Invalidates any pending preset-reconfig task; RT callback crossfades smoothly to downmix.
            transitionGeneration &+= 1
            SpatialRenderSync_SetMuted(sync, false)
            SpatialRenderSync_SetTargetMode(sync, 0)
            return
        }

        let desiredPreset = SpatialOutputAU.factoryPresetID(for: newMode, outputType: detectedOutputType)
        let currentMixerPreset = SpatialMixerRenderer_GetPresetID(mixer)
        let currentMixerOutType = SpatialMixerRenderer_GetOutputType(mixer)
        let needsPresetReapply = (currentMixerPreset != desiredPreset || currentMixerOutType != detectedOutputType.rawValue)

        // Reset or rebuild AUSpatialMixer strictly OFF the real-time render thread:
        // apply immediately when paused/stopped, or fade down ~15 ms -> quiesce ->
        // reset/re-init -> fade up ~15 ms when playing.
        transitionGeneration &+= 1
        let generation = transitionGeneration

        if !isPlaying {
            if needsPresetReapply {
                let status = SpatialMixerRenderer_ApplyPresetAndOutputType(mixer, desiredPreset, detectedOutputType.rawValue)
                if status == 0 {
                    activePresetID = desiredPreset
                } else {
                    lastLoadError = "Failed to switch AUSpatialMixer preset (OSStatus \(status))."
                }
            } else {
                SpatialMixerRenderer_Reset(mixer)
                activePresetID = desiredPreset
            }
            SpatialRenderSync_SetTargetMode(sync, 1)
            SpatialRenderSync_SetActiveMode(sync, 1)
            return
        }

        SpatialRenderSync_SetMuted(sync, true)

        Task { @MainActor [weak self] in
            var waitedNs: UInt64 = 0
            let maxWaitNs: UInt64 = 100_000_000 // 100 ms bounded wait
            while waitedNs < maxWaitNs {
                guard let self = self, self.transitionGeneration == generation else { return }
                if SpatialRenderSync_IsQuiesced(sync) && !SpatialRenderSync_IsInRender(sync) {
                    break
                }
                try? await Task.sleep(nanoseconds: 3_000_000)
                waitedNs += 3_000_000
            }

            guard let self = self,
                  self.transitionGeneration == generation,
                  let liveCtx = self.renderContext,
                  let liveMixer = liveCtx.pointee.mixer else {
                return
            }

            // Fallback: if audio callback was stalled/suspended and never quiesced, stop AUHAL briefly.
            var stoppedForReconfig = false
            if self.isPlaying && (!SpatialRenderSync_IsQuiesced(sync) || SpatialRenderSync_IsInRender(sync)) {
                self.outputAU.stop()
                stoppedForReconfig = true
            }

            if needsPresetReapply {
                let status = SpatialMixerRenderer_ApplyPresetAndOutputType(
                    liveMixer,
                    desiredPreset,
                    self.detectedOutputType.rawValue
                )
                if status == 0 {
                    self.activePresetID = desiredPreset
                } else {
                    self.lastLoadError = "Failed to switch AUSpatialMixer preset (OSStatus \(status))."
                }
            } else {
                SpatialMixerRenderer_Reset(liveMixer)
                self.activePresetID = desiredPreset
            }

            SpatialRenderSync_SetTargetMode(sync, 1)
            SpatialRenderSync_SetActiveMode(sync, 1)
            liveCtx.pointee.currentModeGain = 0.0
            SpatialRenderSync_SetMuted(sync, false)
            SpatialRenderSync_SetQuiesced(sync, false)

            if stoppedForReconfig && self.isPlaying {
                do {
                    try self.outputAU.start()
                } catch {
                    self.lastLoadError = error.localizedDescription
                    self.isPlaying = false
                    self.stopEOFMonitor()
                }
            }
        }
    }

    // MARK: - EOF Monitoring

    private func startEOFMonitor() {
        stopEOFMonitor()
        eofMonitorTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkEOFState()
            }
        }
    }

    private func stopEOFMonitor() {
        eofMonitorTimer?.invalidate()
        eofMonitorTimer = nil
    }

    private func checkEOFState() {
        guard isPlaying, !didReachEOF, let mcDecoder = decoder, let rb = ringBuffer, let ctx = renderContext else {
            return
        }
        guard !SpatialRenderSync_IsMuted(ctx.pointee.sync) else { return }

        if mcDecoder.isEOF
            && MCRingBuffer_AvailableToRead(rb) == 0
            && SpatialRenderSync_GetLastPullWasEmpty(ctx.pointee.sync) {
            didReachEOF = true
            pause()
            onPlaybackEnded?()
        }
    }
}
