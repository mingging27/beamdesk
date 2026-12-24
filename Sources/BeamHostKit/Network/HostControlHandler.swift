import Foundation
import BeamCore

/// Control-channel packet dispatch, input injection tracking, and serialized E2EE control sending for `HostServer`.
extension HostServer {
    internal func handleControlPacket(_ packet: OuterPacket, pathKind: TransportPathKind, remoteKey: String, connID: ObjectIdentifier) {
        switch packet.type {
        case .clientHello:
            handleClientHello(packet.payload, pathKind: pathKind, remoteKey: remoteKey, connID: connID)
        case .authConfirm:
            handleAuthConfirm(packet.payload, connID: connID)
        case .encryptedControl:
            handleEncryptedControl(packet.payload, connID: connID)
        default:
            break
        }
    }

    internal func handleEncryptedControl(_ ciphertext: Data, connID: ObjectIdentifier) {
        guard let (plaintext, session) = authCoordinator.decryptActiveControl(ciphertext, from: connID),
              let typeByte = plaintext.first,
              let innerType = InnerPayloadType(rawValue: typeByte) else {
            return
        }
        let body = plaintext.subdata(in: (plaintext.startIndex + 1)..<plaintext.endIndex)

        switch innerType {
        case .numberedInputs:
            if let inputs = NumberedInputs(body: body) { received(inputs, in: session) }
        case .controlJSON:
            if let msg = try? ControlMessage.decodeJSON(body) {
                handleControlMessage(msg)
            }
        default:
            break
        }
    }

    private func noteUserInput() {
        let now = ProcessInfo.processInfo.systemUptime
        idleDisconnectTracker.onUserInput(at: now)
        mediaPipeline.sharpener.onUserInput(now: now)
    }

    /// Both copies of a click or key end up here.
    internal func received(_ inputs: NumberedInputs, in session: E2EESession) {
        inputLock.withLock {
            guard session === authCoordinator.currentSession else { return }
            inputOrder.received(inputs).forEach(injectAndTrack)
        }
    }

    internal func injectAndTrack(_ tracked: TrackedInputPacket) {
        // Never log keystrokes or unicode input contents for user privacy.
        noteUserInput()
        inputInjector.handle(tracked.event)
        if tracked.inputID != 0 && tracked.event.isMeasurableClickOrKey {
            inputCaptureTracker.recordInjectedInput(inputID: tracked.inputID)
        }
    }

    internal func handleControlMessage(_ msg: ControlMessage) {
        switch msg {
        case let .clientDisplayMetrics(widthPx, heightPx):
            guard widthPx >= 320, heightPx >= 320 else { return }
            let shouldRestart = stateLock.withLock { () -> Bool in
                let changed = (clientPixelSize.width != widthPx || clientPixelSize.height != heightPx)
                clientPixelSize = (widthPx, heightPx)
                return changed && isStreaming && streamConfig.resolutionPreset == .codingFit
            }
            if shouldRestart {
                refreshCapture()
            }

        case .pauseStream:
            updatePresence { $0.pause(at: ProcessInfo.processInfo.systemUptime) }

        case .resumeStream:
            updatePresence { $0.resume(at: ProcessInfo.processInfo.systemUptime) }

        case .requestKeyframe:
            captureEngine.requestKeyframe()

        case let .updateConfigPatch(patch):
            let merged = stateLock.withLock { patch.applied(to: self.streamConfig) }
            updateStreamConfig(merged)
            delegate?.hostServerDidUpdateConfig(merged)

        case let .abrFeedback(lossRate, lossSampleCount1s, receivedFPS):
            let inFlight = mediaPipeline.inFlightCount
            stateLock.withLock {
                telemetry.packetLossPercent = lossRate * 100.0
                telemetry.inFlightFrames = inFlight
                if receivedFPS > 0 { telemetry.fps = receivedFPS }
            }
            mediaPipeline.updateClientLossReport(lossRate1s: lossRate, sampleCount1s: lossSampleCount1s)

        case let .connectionReport(report):
            guard let connectionLog else { return }
            let config = mediaPipeline.effectiveConfig.config
            connectionLog.write(
                report,
                path: stateLock.withLock { telemetry.pathKind },
                clientAddress: authCoordinator.currentActiveClientAddress,
                fps: config.fps,
                kbps: config.targetBitrateKbps
            )

        case let .clipboardUpdate(text, originID):
            // Never log clipboard contents for user privacy.
            let enabled = stateLock.withLock { self.streamConfig.clipboardSyncEnabled }
            if enabled {
                delegate?.hostServerDidReceiveRemoteClipboard(text, originID: originID)
            }

        case let .pasteText(id, text, pressReturn):
            noteUserInput()
            Task { [weak self, inputInjector] in
                let failure = await inputInjector.paste(id: id, text: text, pressReturn: pressReturn)
                self?.sendControlMessage(.pasteResult(id: id, failure: failure))
            }

        case .releaseAllInputs:
            inputInjector.releaseAllAndReset()

        case let .disconnect(reason):
            endSession(reason: reason) { authCoordinator.clearActiveSession() }

        default:
            break
        }
    }

    /// Returns once the message has left the Mac, or after 0.3 seconds when it cannot.
    internal func sendControlMessageAndWait(_ msg: ControlMessage) async {
        guard let inner = try? msg.encodeInner() else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = OnceContinuation(continuation)
            let finish: @Sendable () -> Void = { once.resume(returning: ()) }
            controlSender.encryptAndSend(
                sessionProvider: { [weak self] in self?.authCoordinator.currentSession },
                innerData: inner,
                send: { [weak self] packet in
                    guard let self, let connID = self.authCoordinator.currentActiveTCPConnID else {
                        finish()
                        return
                    }
                    self.transport.sendControl(packet, to: connID, completion: finish)
                },
                onSkipped: finish
            )
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.3, execute: finish)
        }
    }

    internal func sendControlMessage(_ msg: ControlMessage) {
        guard let inner = try? msg.encodeInner() else { return }
        controlSender.encryptAndSend(
            sessionProvider: { [weak self] in self?.authCoordinator.currentSession },
            innerData: inner,
            send: { [weak self] packet in
                guard let self, let connID = self.authCoordinator.currentActiveTCPConnID else { return }
                self.transport.sendControl(packet, to: connID)
            }
        )
    }
}
