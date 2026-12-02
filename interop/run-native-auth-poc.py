#!/usr/bin/env python3
"""Capture native authentication evidence; no v1 runtime, Keychain writes or release."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parent.parent


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", nargs="?", type=Path, help="new evidence directory; existing paths are refused")
    parser.add_argument("--quic-channels", action="store_true", help="also verify three active streams and Datagram with public C metadata")
    parser.add_argument("--tcp-mux", action="store_true", help="also verify real TLS multiplexing, flow control, cancellation and FIN")
    parser.add_argument("--control", action="store_true", help="also verify bounded Control messages, mutual Ready, heartbeat and rejection on real TCP mTLS")
    parser.add_argument("--pairing", action="store_true", help="also verify real restricted pairing, local confirmations, NEW pinned Complete, durable trust and NEW mutual main Ready")
    parser.add_argument("--pairing-ui", action="store_true", help="with --app, verify native pairing, trusted main, explicit clipboard receive/download/copy and local unpair over loopback")
    parser.add_argument("--input-platform", action="store_true", help="also construct real CGEvents on the dedicated input thread; no posting or capture")
    parser.add_argument("--input-delivery", action="store_true", help="with --app, post marked keyboard events ONLY to the same test App process and observe its local queue")
    parser.add_argument("--network-input", action="store_true", help="with --app, verify explicit local input authorization and pinned network-to-own-process keyboard delivery/release")
    parser.add_argument("--clipboard", action="store_true", help="also verify provider callbacks using isolated named pasteboards and child readers")
    parser.add_argument("--history", action="store_true", help="also verify WAL/FTS, 10000 history rows, 2000 PNGs, reopen and provider integration")
    parser.add_argument("--app", action="store_true", help="also build an isolated native development .app and verify its real UI/runtime")
    parser.add_argument("--resources", action="store_true", help="with --app, measure actual idle/window/OCR RSS and physical footprint through two 5-minute recovery windows")
    args = parser.parse_args()
    if args.resources and not args.app:
        parser.error("--resources requires --app")
    if args.input_delivery and not args.app:
        parser.error("--input-delivery requires --app")
    if args.network_input and not args.app:
        parser.error("--network-input requires --app")
    if args.pairing_ui and not args.app:
        parser.error("--pairing-ui requires --app")
    stamp = datetime.now(timezone.utc)
    output = (args.output or ROOT / "artifacts/v2-native" / stamp.strftime("auth-%Y%m%dT%H%M%SZ")).resolve()
    output.mkdir(parents=True, exist_ok=False)

    def run(command: list[str], log: str, stderr: str | None = None, timeout: int = 180) -> None:
        print(f"Running: {' '.join(command)}", flush=True)
        with (output / log).open("wb") as destination:
            if stderr:
                with (output / stderr).open("wb") as errors:
                    subprocess.run(command, cwd=ROOT, stdout=destination, stderr=errors, check=True, timeout=timeout)
            else:
                subprocess.run(command, cwd=ROOT, stdout=destination, stderr=subprocess.STDOUT, check=True, timeout=timeout)

    with (output / "environment.txt").open("w") as environment:
        environment.write(stamp.isoformat() + "\n")
        for command in [
            ["sw_vers"], ["uname", "-m"], ["xcode-select", "-p"], ["xcodebuild", "-version"],
            ["xcrun", "--sdk", "macosx", "--show-sdk-version"], ["swift", "--version"],
            ["git", "rev-parse", "HEAD"], ["git", "status", "--short", "--", "Package.swift", "DeskFuseCore", "DeskFuseApp", "interop", "docs/v2-native"],
        ]:
            environment.write(f"$ {' '.join(command)}\n")
            environment.flush()
            subprocess.run(command, cwd=ROOT, stdout=environment, stderr=subprocess.STDOUT, check=True, timeout=30)

    sources = subprocess.check_output(["rg", "--files", "DeskFuseCore", "DeskFuseApp", "DeskFuseAppSupport", "DeskFuseOCR", "DeskFuseOCRWorker", "DeskFuseClipboardWorker", "DeskFuseHIDRecoveryHelper", "DeskFuseMigrationTool", "DeskFuseUpdateHelper", "AudioBroker", "AudioDriver", "CAudioRing", "COpus", "CSQLite", "Tests", "-g", "*.swift", "-g", "*.h", "-g", "*.modulemap"], cwd=ROOT, text=True).splitlines()
    sources.append("interop/run-native-auth-poc.py")
    if args.app:
        sources.append("interop/build-native-dev-app.py")
    hashes = {name: hashlib.sha256((ROOT / name).read_bytes()).hexdigest() for name in sorted(sources)}
    (output / "source-sha256.json").write_text(json.dumps(hashes, indent=2) + "\n")
    try:
        run(["swift", "test", "--package-path", "."], "swift-test.log")
        run(["swift", "run", "--package-path", ".", "--configuration", "release", "deskfuse-input-poc"],
            "input-report.json", "input-build.log")
        run(["swift", "run", "--package-path", ".", "--configuration", "release", "deskfuse-network-poc"],
            "network-report.json", "network-build.log")
        input_report = json.loads((output / "input-report.json").read_text())
        network = json.loads((output / "network-report.json").read_text())
        assert len(input_report["scenarios"]) == 6 and all(item["passed"] for item in input_report["scenarios"])
        assert len(network) == 12 and all(item["passed"] for item in network)
        if args.input_platform:
            run(["swift", "run", "--package-path", ".", "--configuration", "release", "deskfuse-input-platform-poc"],
                "input-platform-report.json", "input-platform-build.log")
            platform = json.loads((output / "input-platform-report.json").read_text())
            assert platform["passed"] and len(platform["scenarios"]) == 4
            assert all(item["passed"] and item["workerThreads"] == 1 and item["stopped"] and item["allEventsMarked"] for item in platform["scenarios"])
            assert all(item["peakQueuedCommands"] <= 128 for item in platform["scenarios"])
            assert all(platform[key] is False for key in ["osEventsPosted", "globalInputCaptured", "accessibilityPrompted", "realTargetDeliveryVerified"])
        for transport in ["tcp", "quic"]:
            cases = [item for item in network if item["transport"] == transport]
            assert {item["scenario"] for item in cases} == {
                "mutualPins", "wrongServerPin", "wrongClientPin", "missingClientCertificate", "pairingWindow", "expiredPairingWindow",
            }
        for item in network:
            if item["scenario"] in {"mutualPins", "pairingWindow"}:
                assert item["payloadEchoed"] and item["tls13ALPNChecks"] == 2 and item["peerCertificateChecks"] == 2
            else:
                assert not item["payloadEchoed"] and not item["serverReady"]
        if args.quic_channels:
            run(["swift", "run", "--package-path", ".", "--configuration", "release", "deskfuse-quic-channels-poc"],
                "quic-channels-report.json", "quic-channels-build.log")
            channels = json.loads((output / "quic-channels-report.json").read_text())
            assert channels["passed"] and channels["datagramEchoed"]
            assert channels["streamRoles"] == [1, 2, 3] and channels["mutualCertificateChecks"] == 2
            assert len(set(channels["clientStreamIDs"])) == 3
            assert channels["clientStreamIDs"] == channels["serverStreamIDs"]
            assert channels["bulkBytes"] == 1_048_576 and 25 <= channels["usableDatagramBytes"] <= 1100
        if args.tcp_mux:
            run(["swift", "run", "--package-path", ".", "--configuration", "release", "deskfuse-tcp-mux-poc"],
                "tcp-mux-report.json", "tcp-mux-build.log")
            mux = json.loads((output / "tcp-mux-report.json").read_text())
            assert all(mux[key] is True for key in ["passed", "bulkHashMatches", "controlEchoed", "inputEchoed",
                                                   "cancellationAcknowledged", "serverInitiatedStreamEchoed"])
            assert mux["bulkBytes"] == 1_048_576 and mux["maximumOutstandingSocketWrites"] == 1
            assert mux["mutualCertificateChecks"] == 2 and mux["framesSent"] == mux["framesReceived"]
            assert mux["peakQueuedSendBytes"] <= 8 * 1024 * 1024 and mux["peakReceiveBytes"] <= 8 * 1024 * 1024
        if args.control:
            run(["swift", "run", "--package-path", ".", "--configuration", "release", "deskfuse-control-poc"],
                "control-report.json", "control-build.log")
            control = json.loads((output / "control-report.json").read_text())
            assert len(control) == 7 and all(item["passed"] for item in control)
            assert {item["scenario"] for item in control} == {
                "mutualReady", "earlyDelivery", "wrongBinding", "oversizedHeader", "missingReady", "unexpectedStream", "socketPinMismatch",
            }
            active = next(item for item in control if item["scenario"] == "mutualReady")
            assert all(active[key] for key in ["largeHashMatches", "reverseMessageReceived", "smallMessageAfterLargeReceived",
                                              "preReadySendRejected", "revocationObserved"])
            assert active["activeEndpoints"] == active["authenticatedSocketPins"] == active["closeCallbacks"] == 2
            assert active["receivedPongs"] >= 2 and active["largeMessageBytes"] == 1_048_576
            assert all(item["activeEndpoints"] == 0 and item["authenticatedSocketPins"] == (0 if item["scenario"] == "socketPinMismatch" else 1)
                       for item in control if item["scenario"] != "mutualReady")
            assert all(item["peakReassemblyBytes"] <= 4 * 1024 * 1024 + 4 and item["peakOutboundBytes"] <= 8 * 1024 * 1024 + 8 for item in control)
        if args.pairing:
            run(["swift", "run", "--package-path", ".", "--configuration", "release", "deskfuse-pairing-poc"],
                "pairing-report.json", "pairing-build.log")
            pairing = json.loads((output / "pairing-report.json").read_text())
            assert len(pairing) == 5 and all(item["passed"] and item["pairingResourcesStopped"] for item in pairing)
            assert {item["scenario"] for item in pairing} == {"fullPairing", "unilateralConfirmation", "cancelled", "expired", "knownPeer"}
            complete = next(item for item in pairing if item["scenario"] == "fullPairing")
            assert complete["initialAuthenticatedSockets"] == complete["newPinnedAuthenticatedSockets"] == complete["completeProcessedWriteReceipts"] == complete["localDurableCommits"] == 2
            assert all(complete[key] for key in ["mutualMainReady", "mainProbeDelivered", "wrongFingerprintRejectedWithoutTrust", "remoteConfirmDidNotVerifyLocal"])
            assert all(item["newPinnedAuthenticatedSockets"] == 0 and not item["mutualMainReady"] and not item["mainProbeDelivered"] for item in pairing if item["scenario"] != "fullPairing")
            assert all(item["maximumReassemblyBytes"] <= 512 and not item["realOutOfBandUserVerification"] and not item["keychainWritten"] and not item["usedGeneralPasteboard"] for item in pairing)
        if args.clipboard:
            run(["swift", "run", "--package-path", ".", "--configuration", "release", "deskfuse-clipboard-poc"],
                "clipboard-report.json", "clipboard-build.log")
            clipboard = json.loads((output / "clipboard-report.json").read_text())
            assert len(clipboard["scenarios"]) == 5 and all(item["passed"] for item in clipboard["scenarios"])
            assert clipboard["usedGeneralPasteboard"] is False and clipboard["emptyFailureObserved"] is False
            assert clipboard["observedCallbacks"] >= 5
        if args.history:
            run(["swift", "run", "--package-path", ".", "--configuration", "release", "deskfuse-history-poc", "--entries", "10000"],
                "history-report.json", "history-build.log")
            history = json.loads((output / "history-report.json").read_text())
            assert all(history[key] is True for key in ["passed", "replayDeduplicated", "oldOfferReadable", "persistedAfterReopen", "historyPublishedToProvider"])
            assert history["entries"] == 10000 and history["actualPNGRepresentations"] == 2000
            assert history["distinctExternalFiles"] == 2000 and history["statistics"]["blobs"] == 12000
            assert history["diagnostics"]["journalMode"] == "wal" and history["diagnostics"]["foreignKeysEnabled"]
            assert history["warmSearchSamples"] == 100
        if args.app:
            run([sys.executable, "interop/build-native-dev-app.py"], "dev-app-build.log")
            app = ROOT / "artifacts/v2-native/DeskFuse Native Dev.app"
            run([str(app / "Contents/MacOS/DeskFuseNativeApp"), "--self-check", "--evidence-directory", str(output)],
                "app-report.json", "app-runtime.log")
            run(["otool", "-L", str(app / "Contents/MacOS/DeskFuseNativeApp")], "app-linked-libraries.txt")
            run(["otool", "-L", str(app / "Contents/Helpers/DeskFuseOCRWorker")], "ocr-worker-linked-libraries.txt")
            app_report = json.loads((output / "app-report.json").read_text())
            assert app_report["bundleID"] == "cc.godd.deskfuse.v2.development"
            assert all(app_report[key] is True for key in ["passed", "startupExitSettled", "offlineFavorite", "copiedExactBytes", "detailLoaded", "emptySearch",
                                                          "windowRecreated", "historySurvivedWindowClose", "materializedBeforeExit", "imageThumbnailLoaded",
                                                          "ocrTextRecognized", "ocrSearchFindsImage", "ocrPreservedImage", "copiedOCRText", "ocrWorkerReaped",
                                                          "changedSelectionDuringOCR", "selectionSurvivedOCR", "ocrAttemptOutcomeRecorded", "ocrDiagnosticsOmitContent"])
            assert all(app_report[key] is False for key in ["usedGeneralPasteboard", "usedV1Data", "keychainWritten", "networkStarted"])
            assert "/usr/lib/libsqlite3.dylib" in (output / "app-linked-libraries.txt").read_text()
            assert "Vision.framework" not in (output / "app-linked-libraries.txt").read_text()
            assert "Vision.framework" in (output / "ocr-worker-linked-libraries.txt").read_text()
            for image in ["history-light.png", "history-dark-narrow.png", "history-error.png", "history-ocr.png"]:
                assert (output / image).stat().st_size > 1000
            if args.pairing_ui:
                run([str(app / "Contents/MacOS/DeskFuseNativeApp"), "--pairing-ui-check", "--evidence-directory", str(output)],
                    "pairing-ui-report.json", "pairing-ui-runtime.log")
                pairing_ui = json.loads((output / "pairing-ui-report.json").read_text())
                assert all(pairing_ui[key] is True for key in ["passed", "preparationSettledOnClose", "receiverConsentPending", "requestWaitsForReceiver", "bothSaved", "trustReloaded",
                                                              "localForgetPersisted", "remoteTrustNotSilentlyRemoved", "windowWasListening",
                                                              "closedWindowStopsPairing", "diagnosticsOmitIdentity", "mutualMainReadyInApp",
                                                              "activeSessionSurvivesWindowClose", "localUnpairStopsMain", "remoteEOFStopsMain",
                                                              "offlinePeerDoesNotAffectHealth", "localFailureStillAffectsHealth", "explicitSendSavedWithoutOverwriteOrClipboard",
                                                              "finderFileSyncNeedsNoManualAction", "finderCopyPublishesOriginalFile", "finderHistoryRestoresBothCopies",
                                                              "clipboardSyncDefaultsOn", "clipboardPauseSaved", "clipboardSyncRestoredOnReconnect", "clipboardAutomaticCopyArrives", "clipboardDeniedWithoutStore", "remoteArrivalDoesNotOverwrite",
                                                              "clipboardInlineCopiedExactly", "clipboardReferenceNotPrematurelyLocal", "clipboardDownloadPreservesSourceSnapshot",
                                                              "clipboardDownloadedCopiedExactly", "clipboardDownloadDoesNotOverwriteLocalCopy", "clipboardPNGDownloadedCopiedExactly",
                                                              "clipboardExplicitReshareMergesLocally", "clipboardHistoryRefreshPublished", "unpairRevokesClipboard", "remoteEOFRevokesClipboard", "inputPermissionDefaultsOn", "inputDisplayAdvertised", "inputDeniedWhenReceiverOff", "clipboardBulkReferenceNotLocal", "clipboardBulkDownloadDoesNotOverwriteLocalCopy",
                                                              "clipboardBulkDownloadedCopiedExactly", "clipboardBulkKeptMainAndInput", "clipboardBulkExplicitReshareMergesLocally"])
                assert all(pairing_ui[key] is False for key in ["usedGeneralPasteboard", "usedV1Data", "keychainWritten", "realOutOfBandUserVerification"])
                for image in ["pairing-awaiting.png", "pairing-request.png", "pairing-saved.png", "devices-connected.png", "clipboard-received.png", "clipboard-dark-narrow.png"]:
                    assert (output / image).stat().st_size > 1000
            if args.input_delivery:
                run([str(app / "Contents/MacOS/DeskFuseNativeApp"), "--input-delivery-check"], "input-delivery-report.json", "input-delivery-runtime.log")
                delivery = json.loads((output / "input-delivery-report.json").read_text())
                assert delivery["passed"] and delivery["osEventsPosted"] and len(delivery["trials"]) == 3
                assert {trial["scenario"] for trial in delivery["trials"]} == {"disconnected", "idleExpiry", "ownerStopped"}
                assert all(delivery[key] is False for key in ["globalHIDPostingPerformed", "globalInputCaptured", "cursorEventsPosted",
                                                              "permissionPrompted", "usedGeneralPasteboard", "usedV1Data", "keychainWritten", "networkStarted"])
                for trial in delivery["trials"]:
                    assert all(trial[key] for key in ["passed", "keyDownObserved", "keyUpObserved", "modifierDownObserved", "modifierUpObserved",
                                                      "orderedPressAndRelease", "revocationObserved", "executorStopped"])
                    assert trial["targetScope"] == "current-process-keyboard-only" and trial["terminalFailure"] == "none"
            if args.network_input:
                run([str(app / "Contents/MacOS/DeskFuseNativeApp"), "--network-input-check"], "network-input-report.json", "network-input-runtime.log")
                network_input = json.loads((output / "network-input-report.json").read_text())
                assert all(network_input[key] is True for key in ["passed", "osEventsPosted", "networkStarted"])
                assert all(network_input[key] is False for key in ["usedGeneralPasteboard", "usedV1Data", "keychainWritten", "globalHIDPostingPerformed",
                                                                   "globalInputCaptured", "cursorEventsPosted", "permissionPrompted", "physicalHardwareReleaseVerified"])
                assert {trial["scenario"] for trial in network_input["trials"]} == {"disconnected", "idleExpiry", "permissionWithdrawal"}
                for trial in network_input["trials"]:
                    assert all(trial[key] for key in ["passed", "defaultDenyWithoutLeaseOrPost", "orderedPressAndRelease", "keyDownObserved", "keyUpObserved",
                                                      "modifierDownObserved", "modifierUpObserved", "targetGateClosed", "executorDrained", "pinnedMainMutualReady"])
                    assert trial["targetFailure"] == "none" and trial["targetScope"] == "current-process-keyboard-only"
                    if trial["scenario"] != "disconnected":
                        assert trial["revokedControlObserved"]
                controller = network_input["controller"]
                assert all(controller[key] for key in ["passed", "automaticRenewalSurvivedOriginalTTL", "captureStoppedBeforeAck", "releaseAckReturnedIdle", "orderedPressAndRelease"])
                assert controller["sourceFailure"] == "none" and controller["targetFailure"] == "none"
                assert controller["targetScope"] == "current-process-keyboard-only"
            if args.resources:
                run([str(app / "Contents/MacOS/DeskFuseNativeApp"), "--resource-check"], "resource-report.json", "resource-runtime.log", timeout=780)
                resources = json.loads((output / "resource-report.json").read_text())
                assert resources["passed"] and resources["windowObjectsReleased"] and resources["networkStillActive"]
                assert resources["windowCycles"] == 20 and resources["batchRecognizedImages"] == 5
                assert resources["firstOCRContainsExpectedText"] and resources["networkPongs"] > 0
                assert resources["ocrWorkerProcessesReaped"] and len(resources["ocrWorkers"]) == 6
                assert all(worker["reaped"] and worker["residentBytes"] > 0 and worker["physicalFootprintBytes"] > 0 for worker in resources["ocrWorkers"])
                assert not resources["usedGeneralPasteboard"] and not resources["keychainWritten"] and not resources["usedV1Data"]
                samples = {item["phase"]: item for item in resources["samples"]}
                for name in ["idle-window-closed-30s", "first-ocr-window-closed-30s", "first-ocr-window-closed-300s",
                             "batch-ocr-window-closed-30s", "batch-ocr-window-closed-300s"]:
                    assert samples[name]["residentBytes"] > 0 and samples[name]["physicalFootprintBytes"] > 0
        test_runs = re.findall(r"Test run with (\d+) tests in (\d+) suites? passed", (output / "swift-test.log").read_text())
        test_count = sum(int(run[0]) for run in test_runs)
        suite_count = sum(int(run[1]) for run in test_runs)
        minimum_tests = 217 if args.network_input else 177 if args.pairing_ui else 146 if args.pairing else 135 if args.app else 130 if args.input_delivery else 129 if args.input_platform else 112 if args.control else 94 if args.history else 79 if args.clipboard else 71 if args.tcp_mux else 49
        assert test_count >= minimum_tests
        verification = {name: hashlib.sha256((ROOT / name).read_bytes()).hexdigest() == digest for name, digest in hashes.items()}
        (output / "source-verification.json").write_text(json.dumps(verification, indent=2) + "\n")
        assert all(verification.values()), "source changed while collecting evidence"
        summary = {
            "scope": "single-host-native-auth-and-pairing-model",
            "unit_tests": test_count, "test_suites": suite_count,
            "input_scenarios": 6, "network_trials": len(network),
            "protocol_frozen": False,
            "native_typed_input_stream_routing_tested": True,
            "network_input_authorization_self_check": args.network_input,
            "network_input_explicit_controls_in_normal_app": True,
            "capture_gate_model_tested_without_global_input": True,
            "global_capture_tap_started": False, "keychain_persistence_exercised": False,
            "os_input_injection_performed": args.input_delivery, "quic_datagram_exercised": args.quic_channels,
            "native_input_thread_and_CGEvent_construction_exercised": args.input_platform,
            "own_process_keyboard_delivery_exercised": args.input_delivery,
            "global_HID_delivery_verified": False,
            "multiple_active_probe_streams_tested": args.quic_channels, "cross_machine_or_windows_interop": False,
            "tcp_multiplexing_exercised": args.tcp_mux,
            "tcp_mutual_ready_and_control_exercised": args.control,
            "tcp_pairing_and_new_pinned_complete_exercised": args.pairing,
            "native_pairing_UI_exercised": args.pairing_ui,
            "native_app_trusted_main_exercised": args.pairing_ui,
            "named_pasteboard_provider_exercised": args.clipboard,
            "persistent_history_exercised": args.history,
            "native_development_app_exercised": args.app,
            "native_resource_baseline_measured": args.resources,
        }
        (output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
        print(f"Passed {test_count} tests, 6 input scenarios, 12 real loopback trials; channels={args.quic_channels}; app={args.app}. Evidence: {output}")
        return 0
    except (AssertionError, subprocess.SubprocessError, ValueError) as error:
        print(f"Evidence failed: {error}; raw output retained at {output}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
