@preconcurrency import Citadel
import NIO
import NIOConcurrencyHelpers
import NIOEmbedded
@preconcurrency import NIOSSH
import XCTest
@testable import Remux

final class SSHTmuxControlTransportTests: XCTestCase {
    func testPasswordResolvedAuthFingerprintChangesWithSecret() {
        let first = ResolvedSSHAuth.password(
            username: "deploy",
            password: "first",
            identityID: UUID(),
            displayLabel: "deploy"
        )
        let second = ResolvedSSHAuth.password(
            username: "deploy",
            password: "second",
            identityID: UUID(),
            displayLabel: "deploy"
        )

        XCTAssertNotEqual(first.authFingerprint, second.authFingerprint)
    }

    func testPasswordResolvedAuthFingerprintDoesNotExposeSecret() {
        let auth = ResolvedSSHAuth.password(
            username: "deploy",
            password: "super-secret",
            identityID: UUID(),
            displayLabel: "deploy"
        )

        XCTAssertFalse(auth.authFingerprint.contains("super-secret"))
        XCTAssertTrue(auth.authFingerprint.hasPrefix("password:"))
    }

    func testPasswordResolvedAuthCarriesUsernameAndDisplayLabel() {
        let identityID = UUID()

        let auth = ResolvedSSHAuth.password(
            username: "deploy",
            password: "secret",
            identityID: identityID,
            displayLabel: "Work password"
        )

        XCTAssertEqual(auth.identityID, identityID)
        XCTAssertEqual(auth.username, "deploy")
        XCTAssertEqual(auth.displayLabel, "Work password")
        XCTAssertEqual(auth.credential, .password("secret"))
    }

    func testConfigurationStoresOptionalTraceFlowID() {
        let server = SavedServer(displayName: "Trace Host", host: "example.com", username: "tester")
        let trustedHostStore = TrustedHostStore(
            rootURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
        )

        let defaultConfiguration = SSHTmuxControlConfiguration(
            host: server.host,
            prepareAuthentication: {
                SSHPreparedAuthentication { .passwordBased(username: server.username, password: "pw") }
            },
            hostKeyValidator: trustedHostStore.validator(for: server),
            sessionName: "base"
        )
        XCTAssertNil(defaultConfiguration.traceFlowID)
        XCTAssertEqual(defaultConfiguration.controlNoResponseTimeout, .seconds(15))
        XCTAssertEqual(defaultConfiguration.tmuxExecutable, "tmux")

        let tracedConfiguration = SSHTmuxControlConfiguration(
            host: server.host,
            prepareAuthentication: {
                SSHPreparedAuthentication { .passwordBased(username: server.username, password: "pw") }
            },
            hostKeyValidator: trustedHostStore.validator(for: server),
            connectTimeout: .seconds(10),
            controlNoResponseTimeout: .seconds(12),
            sessionName: "base",
            traceFlowID: "session.open.test"
        )
        XCTAssertEqual(tracedConfiguration.traceFlowID, "session.open.test")
        XCTAssertEqual(tracedConfiguration.connectTimeout, .seconds(10))
        XCTAssertEqual(tracedConfiguration.controlNoResponseTimeout, .seconds(12))
    }

    func testAppDependenciesTmuxConfigurationUsesSavedServerExecutable() {
        let executablePath = "/home/deploy/.local/share/mise/shims/tmux"
        let server = SavedServer(
            displayName: "Custom tmux",
            host: "example.com",
            username: "deploy",
            identityID: UUID(),
            tmuxExecutablePath: executablePath
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let target = SessionTarget(
            server: server,
            workspace: workspace,
            sshAuth: makePasswordAuth(server: server, password: "pw")
        )
        let trustedHostStore = TrustedHostStore(
            rootURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
        )

        let configuration = RemuxAppDependencies.sshConfiguration(
            for: target,
            trustedHostStore: trustedHostStore,
            traceFlowID: nil
        )

        XCTAssertEqual(configuration.tmuxExecutable, executablePath)
    }

    func testAppDependenciesUsesExtendedAuthenticationOnlyForTailscale() {
        let server = SavedServer(
            displayName: "Tailscale",
            host: "100.64.0.10",
            username: "deploy",
            identityID: UUID()
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        let trustedHostStore = TrustedHostStore(
            rootURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
        )
        let broker = TailscaleSSHCheckChallengeBroker()
        let tailscaleTarget = SessionTarget(
            server: server,
            workspace: workspace,
            sshAuth: .none(
                username: server.username,
                identityID: server.identityID,
                displayLabel: server.displayName
            )
        )
        let passwordTarget = SessionTarget(
            server: server,
            workspace: workspace,
            sshAuth: makePasswordAuth(server: server, password: "pw")
        )

        let tailscale = RemuxAppDependencies.sshConfiguration(
            for: tailscaleTarget,
            trustedHostStore: trustedHostStore,
            tailscaleSSHCheckChallengeBroker: broker,
            traceFlowID: nil
        )
        let password = RemuxAppDependencies.sshConfiguration(
            for: passwordTarget,
            trustedHostStore: trustedHostStore,
            tailscaleSSHCheckChallengeBroker: broker,
            traceFlowID: nil
        )

        XCTAssertEqual(tailscale.verificationTimeout, .minutes(5))
        XCTAssertEqual(tailscale.connectTimeout, .seconds(10), "a silent server fails as fast for every sign-in")
        XCTAssertNotNil(tailscale.onTailscaleSSHCheck)
        XCTAssertNil(password.verificationTimeout)
        XCTAssertNil(password.onTailscaleSSHCheck)
    }

    func testSFTPLeaseOpenTimeoutReturnsSuccessfulOperation() async throws {
        let value = try await RemuxSFTPTimeout.run(
            timeout: .seconds(1),
            operation: {
                42
            }
        )

        XCTAssertEqual(value, 42)
    }

    func testSFTPLeaseOpenTimeoutReturnsBeforeStalledOperationCompletes() async {
        let start = DispatchTime.now().uptimeNanoseconds

        do {
            _ = try await RemuxSFTPTimeout.run(
                timeout: .milliseconds(20),
                operation: {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return 42
                }
            )
            XCTFail("expected SFTP lease open to time out")
        } catch let error as RemuxSFTPClientError {
            XCTAssertEqual(error, .operationTimedOut)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        let elapsedMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        XCTAssertLessThan(elapsedMilliseconds, 1_000)
    }

    func testOperationTimeoutWaitsOnWhileProgressContinues() async throws {
        let value = try await RemuxOperationTimeout.run(
            timeout: .milliseconds(30),
            timeoutError: RemuxSSHRootServiceError.channelOpenTimedOut,
            extendWhile: { _ in true },
            operation: {
                try await Task.sleep(for: .milliseconds(200))
                return 42
            }
        )

        XCTAssertEqual(value, 42)
    }

    func testOperationTimeoutEndsAfterAWindowWithoutProgress() async {
        let windows = NIOLockedValueBox(0)
        do {
            _ = try await RemuxOperationTimeout.run(
                timeout: .milliseconds(30),
                timeoutError: RemuxSSHRootServiceError.channelOpenTimedOut,
                extendWhile: { _ in
                    windows.withLockedValue { count in
                        count += 1
                        return count < 3
                    }
                },
                operation: {
                    try await Task.sleep(for: .seconds(5))
                    return 42
                }
            )
            XCTFail("expected the wait to end once progress stopped")
        } catch let error as RemuxSSHRootServiceError {
            XCTAssertEqual(error, .channelOpenTimedOut)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertEqual(windows.withLockedValue { $0 }, 3)
    }

    func testSFTPLeaseOpenTimeoutCleansLateSuccess() async throws {
        let recorder = LateSFTPOpenCleanupRecorder()

        do {
            _ = try await RemuxSFTPTimeout.run(
                timeout: .milliseconds(20),
                operation: {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    return 42
                },
                cleanupLateSuccess: { value in
                    await recorder.record(value)
                }
            )
            XCTFail("expected SFTP lease open to time out")
        } catch let error as RemuxSFTPClientError {
            XCTAssertEqual(error, .operationTimedOut)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        try await Task.sleep(nanoseconds: 200_000_000)
        let cleanedValues = await recorder.values()
        XCTAssertEqual(cleanedValues, [42])
    }

    func testSFTPTimeoutRunsInvalidationBeforeReturning() async {
        let recorder = SFTPTimeoutRecorder()

        do {
            _ = try await RemuxSFTPTimeout.run(
                timeout: .milliseconds(20),
                operation: {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    return 42
                },
                onTimeout: {
                    await recorder.recordInvalidation()
                }
            )
            XCTFail("expected SFTP operation to time out")
        } catch let error as RemuxSFTPClientError {
            XCTAssertEqual(error, .operationTimedOut)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        let didInvalidate = await recorder.didInvalidate
        XCTAssertTrue(didInvalidate)
    }

    func testSFTPLeaseInvalidationReleasesRootOnceWithoutWaitingForHungChildClose() async throws {
        let recorder = SFTPLeaseTeardownRecorder()
        let teardown = RemuxSFTPLeaseTeardown(
            closeChild: {
                await recorder.closeChild()
            },
            releaseRoot: { disposition in
                await recorder.releaseRoot(disposition)
            }
        )
        let start = DispatchTime.now().uptimeNanoseconds

        do {
            _ = try await RemuxSFTPTimeout.run(
                timeout: .milliseconds(20),
                operation: {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                },
                onTimeout: {
                    await teardown.invalidate()
                }
            )
            XCTFail("expected SFTP operation to time out")
        } catch let error as RemuxSFTPClientError {
            XCTAssertEqual(error, .operationTimedOut)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        let elapsedMilliseconds = Double(
            DispatchTime.now().uptimeNanoseconds - start
        ) / 1_000_000
        XCTAssertLessThan(elapsedMilliseconds, 1_000)

        await recorder.waitForChildCloseToStart()
        let isChildCloseFinished = await recorder.isChildCloseFinished
        XCTAssertFalse(isChildCloseFinished)

        try await teardown.close()
        await teardown.invalidate()
        try await teardown.close()

        let childCloseCount = await recorder.childCloseCount
        let rootDispositions = await recorder.rootDispositions
        XCTAssertEqual(childCloseCount, 1)
        XCTAssertEqual(rootDispositions, [.invalidated])

        await recorder.finishChildClose()
    }

    func testSFTPLeaseCloseTimeoutInvalidatesRootOnce() async throws {
        let recorder = SFTPLeaseTeardownRecorder()
        let teardown = RemuxSFTPLeaseTeardown(
            closeChild: {
                throw RemuxSFTPClientError.operationTimedOut
            },
            releaseRoot: { disposition in
                await recorder.releaseRoot(disposition)
            }
        )

        do {
            try await teardown.close()
            XCTFail("expected SFTP child close timeout")
        } catch let error as RemuxSFTPClientError {
            XCTAssertEqual(error, .operationTimedOut)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        try await teardown.close()
        await teardown.invalidate()

        let rootDispositions = await recorder.rootDispositions
        XCTAssertEqual(rootDispositions, [.invalidated])
    }

    func testSFTPLeaseTeardownRejectsFollowUpWorkAfterInvalidation() async throws {
        let teardown = RemuxSFTPLeaseTeardown(
            closeChild: {},
            releaseRoot: { _ in }
        )

        try await teardown.checkActive()
        await teardown.invalidate()

        do {
            try await teardown.checkActive()
            XCTFail("expected invalidated SFTP lease to reject follow-up work")
        } catch let error as RemuxSFTPClientError {
            XCTAssertEqual(error, .operationTimedOut)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testSFTPLeaseTeardownReportsSessionShutdownReason() async {
        let teardown = RemuxSFTPLeaseTeardown(
            closeChild: {},
            releaseRoot: { _ in }
        )

        await teardown.invalidate(reason: .sessionUnavailable)

        do {
            try await teardown.checkActive()
            XCTFail("expected session shutdown to reject follow-up work")
        } catch let error as RemuxSFTPClientError {
            XCTAssertEqual(error, .sessionUnavailable)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testSFTPTimeoutCancellationCleansLateSuccess() async throws {
        let recorder = LateSFTPOpenCleanupRecorder()
        let task = Task {
            try await RemuxSFTPTimeout.run(
                timeout: .seconds(5),
                operation: {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    return 42
                },
                cleanupLateSuccess: { value in
                    await recorder.record(value)
                }
            )
        }

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected SFTP operation cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        try await Task.sleep(nanoseconds: 200_000_000)
        let cleanedValues = await recorder.values()
        XCTAssertEqual(cleanedValues, [42])
    }

    func testDirectTCPIPTargetBuildsNIOSSHChannelType() throws {
        let target = try RemuxSSHDirectTCPIPTarget(
            host: "127.0.0.1",
            port: 8_080
        )
        let originatorAddress = try SocketAddress(
            ipAddress: "127.0.0.1",
            port: 49_152
        )

        XCTAssertEqual(
            target.channelType(originatorAddress: originatorAddress),
            .directTCPIP(.init(
                targetHost: "127.0.0.1",
                targetPort: 8_080,
                originatorAddress: originatorAddress
            ))
        )
    }

    func testDirectTCPIPTargetRejectsEmptyHost() {
        XCTAssertThrowsError(
            try RemuxSSHDirectTCPIPTarget(host: "", port: 80)
        ) { error in
            XCTAssertEqual(error as? RemuxSSHDirectTCPIPTargetError, .invalidHost)
        }
    }

    func testDirectTCPIPTargetRejectsPortsOutsideUInt16Range() {
        for port in [-1, 0, Int(UInt16.max) + 1] {
            XCTAssertThrowsError(
                try RemuxSSHDirectTCPIPTarget(host: "localhost", port: port)
            ) { error in
                XCTAssertEqual(
                    error as? RemuxSSHDirectTCPIPTargetError,
                    .invalidPort(port)
                )
            }
        }
    }

    func testSSHRootServiceKeyIsServerAndCredentialScoped() {
        let server = SavedServer(
            displayName: "Build Host",
            host: "server.example.com",
            username: "tester"
        )
        let base = SavedWorkspace(serverID: server.id, sessionName: "base")
        let logs = SavedWorkspace(serverID: server.id, sessionName: "logs")

        let baseTarget = SessionTarget(
            server: server,
            workspace: base,
            sshAuth: makePasswordAuth(server: server, password: "test-password")
        )
        let logsTarget = SessionTarget(
            server: server,
            workspace: logs,
            sshAuth: makePasswordAuth(server: server, password: "test-password")
        )
        let changedPasswordTarget = SessionTarget(
            server: server,
            workspace: base,
            sshAuth: makePasswordAuth(server: server, password: "other-test-password")
        )
        let changedSavedUserPreservedAuthTarget = SessionTarget(
            server: SavedServer(
                id: server.id,
                displayName: server.displayName,
                host: server.host,
                username: "other-tester",
                identityID: server.identityID
            ),
            workspace: base,
            sshAuth: baseTarget.sshAuth
        )
        let changedAuthUserTarget = SessionTarget(
            server: SavedServer(
                id: server.id,
                displayName: server.displayName,
                host: server.host,
                username: "other-tester",
                identityID: server.identityID
            ),
            workspace: base,
            sshAuth: makePasswordAuth(
                server: server,
                username: "other-tester",
                password: "test-password"
            )
        )

        XCTAssertEqual(
            RemuxSSHRootKey(target: baseTarget, purpose: .interactive),
            RemuxSSHRootKey(target: logsTarget, purpose: .interactive)
        )
        XCTAssertNotEqual(
            RemuxSSHRootKey(target: baseTarget, purpose: .interactive),
            RemuxSSHRootKey(target: changedPasswordTarget, purpose: .interactive)
        )
        XCTAssertEqual(
            RemuxSSHRootKey(target: baseTarget, purpose: .interactive),
            RemuxSSHRootKey(target: changedSavedUserPreservedAuthTarget, purpose: .interactive)
        )
        XCTAssertNotEqual(
            RemuxSSHRootKey(target: baseTarget, purpose: .interactive),
            RemuxSSHRootKey(target: changedAuthUserTarget, purpose: .interactive)
        )
    }

    func testSSHRootServiceReusableReleaseKeepsRootIdleReusable() async {
        let pool = RemuxSSHRootService(idleTimeout: .seconds(60))
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(
            for: key,
            activeLeaseCount: 1
        )

        await pool.releaseEntryForTesting(
            for: key,
            generation: generation,
            disposition: .reusable
        )

        let entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.generation, generation)
        XCTAssertEqual(entry?.readiness, .ready)
        XCTAssertEqual(entry?.activeLeaseCount, 0)
        XCTAssertEqual(entry?.isIdleCloseScheduled, true)
        await pool.closeAllConnectionsForTesting()
    }

    func testSSHRootServiceInvalidatedReleaseRemovesRoot() async {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(
            for: key,
            activeLeaseCount: 1
        )

        await pool.releaseEntryForTesting(
            for: key,
            generation: generation,
            disposition: .invalidated
        )

        let snapshot = await pool.snapshot()
        XCTAssertNil(snapshot.entry(for: key))
        XCTAssertEqual(snapshot.entryCount, 0)
    }

    func testSSHRootServiceLeaseCancelsIdleCloseAndIncrementsActiveCount() async throws {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(
            for: key,
            activeLeaseCount: 0,
            idleCloseScheduled: true
        )
        let reservedID = await pool.reserveEntryForTesting(for: key)?.reservationID
        let reservationID = try XCTUnwrap(reservedID)

        try await pool.leaseEntryForTesting(
            for: key,
            generation: generation,
            reservationID: reservationID
        )

        let entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.activeLeaseCount, 1)
        XCTAssertEqual(entry?.reservationCount, 0)
        XCTAssertEqual(entry?.isIdleCloseScheduled, false)
        await pool.closeAllConnectionsForTesting()
    }

    func testSSHRootServiceSecondReservationSharesRoot() async throws {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(for: key)

        // SSH multiplexes session channels over one authenticated
        // connection: concurrent opens to the same server share the
        // root (and its in-flight authentication) instead of paying
        // a full TCP + auth handshake each.
        let first = await pool.reserveEntryForTesting(for: key)
        let second = await pool.reserveEntryForTesting(for: key)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)

        let entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.generation, generation)
        XCTAssertEqual(entry?.reservationCount, 2)
        XCTAssertEqual(entry?.activeLeaseCount, 0)
        await pool.closeAllConnectionsForTesting()
    }

    func testSuspectConnectionTakesNoNewConsumers() async throws {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let suspect = await pool.insertEntryForTesting(for: key)
        let other = await pool.insertEntryForTesting(for: key, alongsideExisting: true)
        await pool.markSuspectForTesting(generation: suspect)

        let reserved = await pool.reserveEntryForTesting(for: key)

        XCTAssertEqual(reserved?.generation, other, "a new consumer went to the suspect connection")
        let entries = await pool.snapshot().entries(for: key)
        XCTAssertEqual(entries.first { $0.generation == suspect }?.isSuspect, true)
        XCTAssertEqual(entries.first { $0.generation == suspect }?.reservationCount, 0)
        await pool.closeAllConnectionsForTesting()
    }

    func testSuspectConnectionAloneTakesNoNewConsumers() async throws {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let suspect = await pool.insertEntryForTesting(for: key)
        await pool.markSuspectForTesting(generation: suspect)

        let reserved = await pool.reserveEntryForTesting(for: key)

        XCTAssertNil(reserved, "with only a suspect connection, a new consumer must get a new one")
        await pool.closeAllConnectionsForTesting()
    }

    func testSpareTakesConsumersOnlyOnceSignedIn() async throws {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let suspect = await pool.insertEntryForTesting(for: key)
        await pool.markSuspectForTesting(generation: suspect)
        let spare = await pool.insertEntryForTesting(
            for: key,
            readiness: .connecting,
            isSpare: true,
            alongsideExisting: true
        )

        let whileSigningIn = await pool.reserveEntryForTesting(for: key)
        await pool.markAuthenticationSucceededForTesting(for: key, generation: spare)
        let onceSignedIn = await pool.reserveEntryForTesting(for: key)

        XCTAssertNil(whileSigningIn, "a consumer waited on a spare's sign-in, which gives up if the server asks")
        XCTAssertEqual(onceSignedIn?.generation, spare)
        await pool.closeAllConnectionsForTesting()
    }

    func testSuspicionPassesOverASignInThatAlreadyFailed() async throws {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let suspect = await pool.insertEntryForTesting(for: key, configuration: makeRefusedRootConfiguration())
        let failed = RemuxSSHRootAttempt { throw SSHTmuxControlTransportError.closed }
        _ = try? await failed.task.value
        await pool.insertEntryForTesting(for: key, readiness: .connecting, alongsideExisting: true, attempt: failed)

        let startedSpare = await pool.suspectForTesting(for: key, generation: suspect)

        XCTAssertTrue(startedSpare, "a sign-in that already failed counted as one under way")
        await pool.closeAllConnectionsForTesting()
    }

    func testSuspicionSharesASignInAlreadyUnderWay() async throws {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let suspect = await pool.insertEntryForTesting(for: key, configuration: makeRefusedRootConfiguration())
        await pool.insertEntryForTesting(for: key, readiness: .connecting, alongsideExisting: true)

        let startedSpare = await pool.suspectForTesting(for: key, generation: suspect)

        XCTAssertFalse(startedSpare, "a second sign-in started beside one already under way")
        await pool.closeAllConnectionsForTesting()
    }

    func testPrewarmSkipsASuspectConnection() async throws {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let suspect = await pool.insertEntryForTesting(for: key)
        await pool.markSuspectForTesting(generation: suspect)

        let prewarmed = await pool.prewarmGenerationForTesting(
            for: key,
            configuration: makeRefusedRootConfiguration()
        )

        XCTAssertNotEqual(prewarmed, suspect, "a prewarm reused the suspect connection")
        await pool.closeAllConnectionsForTesting()
    }

    func testConnectionAskingNoOneGivesUpATailscaleCheck() throws {
        let shown = NIOLockedValueBox(0)
        let refused = makeRefusedRootConfiguration()
        let configuration = RemuxSSHRootConfiguration(
            host: refused.host,
            port: refused.port,
            prepareAuthentication: refused.prepareAuthentication,
            hostKeyValidator: refused.hostKeyValidator,
            connectTimeout: .seconds(2),
            verificationTimeout: .seconds(90),
            onTailscaleSSHCheck: { _ in shown.withLockedValue { $0 += 1 } }
        )
        let cancelled = NIOLockedValueBox(false)
        let challenge = try XCTUnwrap(TailscaleSSHCheckChallenge.parse(
            from: "# To authenticate, visit: https://login.tailscale.com/a/5fb81378394f\n"
        ))
        let request = TailscaleSSHCheckRequest(
            id: UUID(),
            challenge: challenge,
            cancel: { cancelled.withLockedValue { $0 = true } }
        )

        let quiet = configuration.askingNoOne
        quiet.onTailscaleSSHCheck?(.presented(request))

        XCTAssertTrue(cancelled.withLockedValue { $0 }, "the check was not given up")
        XCTAssertEqual(shown.withLockedValue { $0 }, 0, "the check reached the screen")
        XCTAssertEqual(quiet.verificationTimeout, configuration.verificationTimeout)
        XCTAssertEqual(quiet.connectTimeout, configuration.connectTimeout)
        XCTAssertEqual(quiet.host, configuration.host)
        XCTAssertEqual(quiet.port, configuration.port)
    }

    func testSSHRootServiceSeparatesInteractiveAndTransferConnections() async throws {
        let pool = RemuxSSHRootService()
        let serverID = UUID()
        let interactive = makeSSHRootKey(serverID: serverID, purpose: .interactive)
        let transfer = makeSSHRootKey(serverID: serverID, purpose: .transfer)
        XCTAssertNotEqual(interactive, transfer)

        let interactiveGeneration = await pool.insertEntryForTesting(for: interactive)
        let transferGeneration = await pool.insertEntryForTesting(for: transfer)

        let snapshot = await pool.snapshot()
        XCTAssertEqual(snapshot.entryCount, 2)
        XCTAssertEqual(snapshot.entry(for: interactive)?.generation, interactiveGeneration)
        XCTAssertEqual(snapshot.entry(for: transfer)?.generation, transferGeneration)
        await pool.closeAllConnectionsForTesting()
    }

    func testSSHRootServiceSharesOneRootWithoutAConsumerLimit() async throws {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(for: key, activeLeaseCount: 20)

        // The server decides how many sessions a connection takes; the pool sends every consumer to the one
        // connection until the server refuses one.
        let reserved = await pool.reserveEntryForTesting(for: key)
        XCTAssertEqual(reserved?.generation, generation)
        await pool.closeAllConnectionsForTesting()
    }

    func testSSHRootServiceRefusalKeepsRootAndSendsNewConsumersToAnotherRoot() async throws {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let first = await pool.insertEntryForTesting(for: key, activeLeaseCount: 3)

        // The refused consumer gives its lease back; the connection keeps the two sessions that filled it.
        let othersRemain = await pool.releaseEntryAfterRefusalForTesting(for: key, generation: first)
        XCTAssertTrue(othersRemain, "the refusal was about the sessions already on the connection")
        var entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.generation, first)
        XCTAssertEqual(entry?.activeLeaseCount, 2)
        XCTAssertEqual(entry?.isRefusingSessions, true)

        // Nobody else gets a place on it: the next consumer signs in a second pooled connection.
        let none = await pool.reserveEntryForTesting(for: key)
        XCTAssertNil(none)
        let (second, generations) = await pool.preparedGenerationForTesting(
            for: key,
            configuration: makeRefusedRootConfiguration()
        )
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(generations, [first, second])

        // A session given back on the first frees a place there, so new consumers go back to it.
        await pool.releaseEntryForTesting(for: key, generation: first, disposition: .reusable)
        entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.isRefusingSessions, false)
        let reserved = await pool.reserveEntryForTesting(for: key)
        XCTAssertEqual(reserved?.generation, first)
        await pool.closeAllConnectionsForTesting()
    }

    /// A connection that can't be opened comes out as the one error the app owns for it, with the system's reason,
    /// whatever the transport reported underneath.
    func testAConnectionThatCantOpenIsReportedAsUnreachable() async {
        do {
            _ = try await RemuxSSHRootBootstrap.authenticate(
                using: makeRefusedRootConfiguration(),
                trace: RemuxTransportStartupTrace(flowID: nil)
            )
            XCTFail("expected the connection to fail")
        } catch {
            guard case .unreachable? = error as? RemuxSSHConnectError else {
                return XCTFail("expected an unreachable server, got \(error)")
            }
            let reason = GhosttyTerminalDisconnectReasonClassifier.transportStartFailure(error)
            XCTAssertEqual(reason.kind, .serverUnreachable)
            XCTAssertEqual(reason.cause, .connectionRefused)
            XCTAssertNil(reason.detail)
        }
    }

    /// Private and VPN-range IPv4 addresses are connected to as they are; everything else is looked up, so
    /// IPv6-only networks still translate public addresses, and addresses iOS never translates keep the lookup.
    func testOnlyPrivateAndSharedRangeIPv4AddressesSkipTheLookup() {
        for host in ["10.1.2.3", "172.16.0.1", "172.31.255.254", "192.168.1.5", "100.64.0.1", "100.118.24.87", "100.127.255.254"] {
            let address = RemuxSSHHostAddress.localIPv4(host, port: 2222)
            XCTAssertEqual(address?.ipAddress, host, host)
            XCTAssertEqual(address?.port, 2222, host)
        }
        for host in [
            "127.0.0.1", "169.254.3.4", "172.15.0.1", "172.32.0.1", "100.63.255.255", "100.128.0.1",
            "8.8.8.8", "140.82.114.4", "localhost", "mac.example.ts.net", "fd7a:115c:a1e0::1",
            "10.5", "10.0.0.256", "", " 10.0.0.1",
        ] {
            XCTAssertNil(RemuxSSHHostAddress.localIPv4(host, port: 22), host)
        }
        // A saved port outside 1...65535 never reaches SocketAddress, which traps on it.
        for port in [0, 65536, -1] {
            XCTAssertNil(RemuxSSHHostAddress.localIPv4("10.1.2.3", port: port), "\(port)")
        }
        XCTAssertNotNil(RemuxSSHHostAddress.localIPv4("10.1.2.3", port: 65535))
    }

    /// A server that turns the sign-in down comes out as Authentication Failed by the error's type, through the
    /// real bootstrap. The test server rejects any sign-in for a user other than its own, as a wrong password is.
    func testASignInTheServerTurnsDownIsAnAuthenticationFailure() async throws {
        let server = try await SSHPublicKeyLiveTestServer.start(username: "remux")
        defer { server.stop() }
        let loopback = makeLoopbackSession(port: server.port)
        try loopback.trustedHostStore.trustHostKey(loopback.challenge(for: server))
        let configuration = RemuxSSHRootConfiguration(
            host: loopback.server.host,
            port: loopback.server.port,
            prepareAuthentication: {
                try SSHAuthenticationMethodFactory.prepare(username: "someone-else", credential: .password("wrong"))
            },
            hostKeyValidator: loopback.trustedHostStore.validator(for: loopback.server),
            connectTimeout: .seconds(5)
        )

        do {
            _ = try await RemuxSSHRootBootstrap.authenticate(
                using: configuration,
                trace: RemuxTransportStartupTrace(flowID: nil)
            )
            XCTFail("expected the server to turn the sign-in down")
        } catch {
            XCTAssertEqual(
                GhosttyTerminalDisconnectReasonClassifier.transportStartFailure(error).kind,
                .authentication,
                "\(error)"
            )
        }
    }

    /// A port saved outside 1...65535 is turned down before either route is tried, with the editor's own words, rather
    /// than reported as a server that couldn't be reached.
    func testAnOutOfRangePortIsAConfigurationErrorNotAnUnreachableServer() async {
        let refused = makeRefusedRootConfiguration()
        for (host, port) in [("10.1.2.3", 65536), ("server.example.test", 0)] {
            let configuration = RemuxSSHRootConfiguration(
                host: host,
                port: port,
                prepareAuthentication: refused.prepareAuthentication,
                hostKeyValidator: refused.hostKeyValidator,
                connectTimeout: .seconds(2)
            )
            do {
                _ = try await RemuxSSHRootBootstrap.authenticate(
                    using: configuration,
                    trace: RemuxTransportStartupTrace(flowID: nil)
                )
                XCTFail("expected \(host):\(port) to be turned down")
            } catch {
                XCTAssertEqual(error as? RemuxSSHConfigurationError, .invalidPort(port), "\(error)")
                let reason = GhosttyTerminalDisconnectReasonClassifier.transportStartFailure(error)
                XCTAssertEqual(reason.kind, .invalidSettings)
                XCTAssertEqual(reason.cause, .invalidPort)
            }
        }
    }

    /// Which cause a failed connection names, from every address Happy Eyeballs tried. A refusal on any address
    /// means the server is there but not taking SSH on that port, so it names the failure even beside timeouts;
    /// nothing but timeouts and missing routes means nothing answered; an unknown name, with no address to try, means
    /// the name didn't resolve. Anything else, such as a resolver that couldn't answer, names no cause.
    func testAFailedConnectionNamesItsCauseFromEveryAttempt() {
        func cause(ofAttempts codes: [Int32]) -> TerminalDisconnectReason.Cause? {
            RemuxSSHConnectError.cause(
                attempts: codes.map { IOError(errnoCode: $0, reason: "connect") },
                lookupErrorCode: nil,
                host: "lab.example.test"
            )
        }
        XCTAssertEqual(cause(ofAttempts: [ETIMEDOUT, ECONNREFUSED]), .connectionRefused)
        XCTAssertEqual(cause(ofAttempts: [ECONNREFUSED, ENETUNREACH]), .connectionRefused)
        XCTAssertEqual(cause(ofAttempts: [ETIMEDOUT, ENETUNREACH, EHOSTUNREACH, EHOSTDOWN]), .noAnswer)
        XCTAssertNil(cause(ofAttempts: [ETIMEDOUT, EACCES]))
        XCTAssertEqual(
            RemuxSSHConnectError.cause(attempts: [], lookupErrorCode: Int(EAI_NONAME), host: "lab.example.test"),
            .nameNotFound(host: "lab.example.test")
        )
        XCTAssertNil(RemuxSSHConnectError.cause(attempts: [], lookupErrorCode: Int(EAI_AGAIN), host: "lab.example.test"))
    }

    /// A lookup that fails reaches the cause through the rule above. NIO's lookup error can't be made outside NIO, so
    /// this asks the system's resolver for a name that can't exist, and compares the cause with the rule's reading of
    /// whatever it answered.
    func testALookupFailureCarriesTheResolversAnswer() async {
        let refused = makeRefusedRootConfiguration()
        let configuration = RemuxSSHRootConfiguration(
            host: "remux-test.invalid",
            port: 22,
            prepareAuthentication: refused.prepareAuthentication,
            hostKeyValidator: refused.hostKeyValidator,
            connectTimeout: .seconds(5)
        )

        do {
            _ = try await RemuxSSHRootBootstrap.authenticate(
                using: configuration,
                trace: RemuxTransportStartupTrace(flowID: nil)
            )
            XCTFail("expected the lookup to fail")
        } catch {
            guard case .unreachable(let underlying)? = error as? RemuxSSHConnectError,
                  let connectionError = underlying as? NIOConnectionError,
                  let unknownHost = (connectionError.dnsAError ?? connectionError.dnsAAAAError)
                      as? SocketAddressError.UnknownHost else {
                return XCTFail("expected a failed lookup, got \(error)")
            }
            let reason = GhosttyTerminalDisconnectReasonClassifier.transportStartFailure(error)
            XCTAssertEqual(reason.kind, .serverUnreachable)
            XCTAssertEqual(
                reason.cause,
                RemuxSSHConnectError.cause(
                    attempts: connectionError.connectionErrors.map(\.error),
                    lookupErrorCode: unknownHost.errorCode,
                    host: "remux-test.invalid"
                )
            )
            XCTAssertNil(reason.detail)
        }
    }

    func testSSHRootServiceRefusalOnALoneLeaseLeavesRootTakingConsumers() async throws {
        let pool = RemuxSSHRootService(idleTimeout: .seconds(60))
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(for: key, activeLeaseCount: 1)

        let othersRemain = await pool.releaseEntryAfterRefusalForTesting(for: key, generation: generation)
        XCTAssertFalse(othersRemain, "a refusal with nothing else on the connection: the server refuses outright")

        // With nothing else on it, the refusal can't be about this connection's sessions.
        let entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.activeLeaseCount, 0)
        XCTAssertEqual(entry?.isRefusingSessions, false)
        XCTAssertEqual(entry?.isIdleCloseScheduled, true)
        await pool.closeAllConnectionsForTesting()
    }

    func testSSHRootServiceInvalidatingOneRootKeepsTheKeysOtherRoot() async throws {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let first = await pool.insertEntryForTesting(for: key, activeLeaseCount: 1, isRefusingSessions: true)
        let second = await pool.insertEntryForTesting(for: key, activeLeaseCount: 1, alongsideExisting: true)

        await pool.releaseEntryForTesting(for: key, generation: first, disposition: .invalidated)

        let snapshot = await pool.snapshot()
        XCTAssertEqual(snapshot.entries(for: key).map(\.generation), [second])
        let reserved = await pool.reserveEntryForTesting(for: key)
        XCTAssertEqual(reserved?.generation, second)
        await pool.closeAllConnectionsForTesting()
    }

    func testSSHRootServiceClaimRequiresMatchingReservation() async throws {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(for: key)
        let reservedID = await pool.reserveEntryForTesting(for: key)?.reservationID
        let reservationID = try XCTUnwrap(reservedID)

        do {
            try await pool.leaseEntryForTesting(
                for: key,
                generation: generation,
                reservationID: UUID()
            )
            XCTFail("expected stale reservation to fail")
        } catch let error as RemuxSSHRootServiceError {
            XCTAssertEqual(error, .closed)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        var entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.reservationCount, 1)
        XCTAssertEqual(entry?.activeLeaseCount, 0)

        try await pool.leaseEntryForTesting(
            for: key,
            generation: generation,
            reservationID: reservationID
        )

        entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.reservationCount, 0)
        XCTAssertEqual(entry?.activeLeaseCount, 1)
        await pool.closeAllConnectionsForTesting()
    }

    func testSSHRootServiceReleasedReservationReturnsRootToIdle() async throws {
        let pool = RemuxSSHRootService(idleTimeout: .seconds(60))
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(for: key)
        let reservedID = await pool.reserveEntryForTesting(for: key)?.reservationID
        let reservationID = try XCTUnwrap(reservedID)

        await pool.releaseReservationForTesting(
            for: key,
            generation: generation,
            reservationID: reservationID
        )

        let entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.reservationCount, 0)
        XCTAssertEqual(entry?.activeLeaseCount, 0)
        XCTAssertEqual(entry?.isIdleCloseScheduled, true)
        await pool.closeAllConnectionsForTesting()
    }

    func testSSHRootServiceReusableReleasesMultipleLeasesIndependently() async {
        let pool = RemuxSSHRootService(idleTimeout: .seconds(60))
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(
            for: key,
            activeLeaseCount: 2
        )

        await pool.releaseEntryForTesting(
            for: key,
            generation: generation,
            disposition: .reusable
        )

        var entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.activeLeaseCount, 1)
        XCTAssertEqual(entry?.isIdleCloseScheduled, false)

        await pool.releaseEntryForTesting(
            for: key,
            generation: generation,
            disposition: .reusable
        )

        entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.activeLeaseCount, 0)
        XCTAssertEqual(entry?.isIdleCloseScheduled, true)
        await pool.closeAllConnectionsForTesting()
    }

    func testSSHRootServiceInvalidationRetiresSharedRootUntilLastLease() async {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(
            for: key,
            activeLeaseCount: 2
        )

        // One session invalidates: the root leaves the pool (no new
        // leases) but must NOT close under the sibling still using it.
        await pool.releaseEntryForTesting(
            for: key,
            generation: generation,
            disposition: .invalidated
        )

        var snapshot = await pool.snapshot()
        XCTAssertNil(snapshot.entry(for: key))
        XCTAssertEqual(snapshot.retiredCount, 1)

        // The sibling's release drains the retired root.
        await pool.releaseEntryForTesting(
            for: key,
            generation: generation,
            disposition: .reusable
        )
        snapshot = await pool.snapshot()
        XCTAssertEqual(snapshot.retiredCount, 0)
    }

    func testSSHRootServiceStaleReservationDoesNotOwnRetiredSharedRootClose() async {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let reservationID = UUID()
        let generation = await pool.insertEntryForTesting(
            for: key,
            activeLeaseCount: 2,
            reservationID: reservationID
        )

        await pool.releaseEntryForTesting(
            for: key,
            generation: generation,
            disposition: .invalidated
        )

        var snapshot = await pool.snapshot()
        XCTAssertNil(snapshot.entry(for: key))
        XCTAssertEqual(snapshot.retiredCount, 1)

        let retiredStaleReservationOwnsClose = await pool.staleLeaseShouldCloseConnectionForTesting(
            for: key,
            generation: generation,
            reservationID: reservationID
        )
        XCTAssertEqual(retiredStaleReservationOwnsClose, false)

        await pool.releaseEntryForTesting(
            for: key,
            generation: generation,
            disposition: .reusable
        )

        snapshot = await pool.snapshot()
        XCTAssertEqual(snapshot.retiredCount, 0)
    }

    func testSSHRootServiceStaleReservationForUnknownRootOwnsClose() async {
        let pool = RemuxSSHRootService()

        let unknownStaleReservationOwnsClose = await pool.staleLeaseShouldCloseConnectionForTesting(
            for: makeSSHRootKey(),
            generation: UUID(),
            reservationID: UUID()
        )
        XCTAssertEqual(unknownStaleReservationOwnsClose, true)
    }

    func testSSHRootServiceCloseIdleConnectionsPreservesActiveEntries() async {
        let pool = RemuxSSHRootService()
        let serverID = UUID()
        let idleKey = makeSSHRootKey(
            serverID: serverID,
            host: "idle.example.com"
        )
        let reservedKey = makeSSHRootKey(
            serverID: serverID,
            host: "reserved.example.com"
        )
        let activeKey = makeSSHRootKey(
            serverID: serverID,
            host: "active.example.com"
        )
        let otherServerKey = makeSSHRootKey(
            serverID: UUID(),
            host: "other.example.com"
        )
        await pool.insertEntryForTesting(for: idleKey, activeLeaseCount: 0)
        await pool.insertEntryForTesting(
            for: reservedKey,
            activeLeaseCount: 0,
            reservationID: UUID()
        )
        await pool.insertEntryForTesting(for: activeKey, activeLeaseCount: 1)
        await pool.insertEntryForTesting(for: otherServerKey, activeLeaseCount: 0)

        await pool.closeIdleConnections(forServerID: serverID)

        let snapshot = await pool.snapshot()
        XCTAssertNil(snapshot.entry(for: idleKey))
        XCTAssertNotNil(snapshot.entry(for: reservedKey))
        XCTAssertNotNil(snapshot.entry(for: activeKey))
        XCTAssertNotNil(snapshot.entry(for: otherServerKey))
        XCTAssertEqual(snapshot.entryCount, 3)
        await pool.closeAllConnectionsForTesting()
    }

    func testSSHRootServiceTestingCleanupEvictsAllEntries() async {
        let pool = RemuxSSHRootService()
        await pool.insertEntryForTesting(
            for: makeSSHRootKey(host: "first.example.com")
        )
        await pool.insertEntryForTesting(
            for: makeSSHRootKey(host: "second.example.com")
        )

        await pool.closeAllConnectionsForTesting()

        let snapshot = await pool.snapshot()
        XCTAssertEqual(snapshot.entryCount, 0)
    }

    func testSSHRootServiceAuthenticationFailureRemovesEntry() async {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(
            for: key,
            readiness: .connecting,
            idleCloseScheduled: true
        )

        await pool.markAuthenticationFailedForTesting(for: key, generation: generation)

        let snapshot = await pool.snapshot()
        XCTAssertNil(snapshot.entry(for: key))
    }

    func testSSHRootServiceAuthenticationSuccessMarksReadyAndSchedulesIdleClose() async {
        let pool = RemuxSSHRootService(idleTimeout: .seconds(60))
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(
            for: key,
            readiness: .connecting,
            activeLeaseCount: 0
        )

        await pool.markAuthenticationSucceededForTesting(for: key, generation: generation)

        let entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.readiness, .ready)
        XCTAssertEqual(entry?.isIdleCloseScheduled, true)
        await pool.closeAllConnectionsForTesting()
    }

    func testSSHRootServiceAuthenticationSuccessKeepsReservedEntryOpen() async {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let reservationID = UUID()
        let generation = await pool.insertEntryForTesting(
            for: key,
            readiness: .connecting,
            activeLeaseCount: 0,
            reservationID: reservationID
        )

        await pool.markAuthenticationSucceededForTesting(for: key, generation: generation)

        _ = reservationID
        let entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.readiness, .ready)
        XCTAssertEqual(entry?.reservationCount, 1)
        XCTAssertEqual(entry?.isIdleCloseScheduled, false)
        await pool.closeAllConnectionsForTesting()
    }

    func testSSHRootServiceClosedIdleRootIsEvicted() async {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(for: key)

        await pool.markRootChannelClosedForTesting(for: key, generation: generation)

        let snapshot = await pool.snapshot()
        XCTAssertNil(snapshot.entry(for: key))
        XCTAssertEqual(snapshot.retiredCount, 0)
    }

    func testSSHRootServiceClosedActiveRootRetiresUntilLeaseReleases() async {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(
            for: key,
            activeLeaseCount: 1
        )

        await pool.markRootChannelClosedForTesting(for: key, generation: generation)

        var snapshot = await pool.snapshot()
        XCTAssertNil(snapshot.entry(for: key))
        XCTAssertEqual(snapshot.retiredCount, 1)

        await pool.releaseEntryForTesting(
            for: key,
            generation: generation,
            disposition: .reusable
        )

        snapshot = await pool.snapshot()
        XCTAssertEqual(snapshot.retiredCount, 0)
    }

    func testSSHRootServiceGenerationMismatchDoesNotMutateCurrentEntry() async {
        let pool = RemuxSSHRootService()
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(
            for: key,
            activeLeaseCount: 1,
            idleCloseScheduled: false
        )

        await pool.releaseEntryForTesting(
            for: key,
            generation: UUID(),
            disposition: .invalidated
        )

        let entry = await pool.snapshot().entry(for: key)
        XCTAssertEqual(entry?.generation, generation)
        XCTAssertEqual(entry?.activeLeaseCount, 1)
        XCTAssertEqual(entry?.isIdleCloseScheduled, false)
        await pool.closeAllConnectionsForTesting()
    }

    func testInboundStreamYieldsBytesInCallOrder() async throws {
        let stream = SSHTmuxControlInboundStream()
        let first = Data("first".utf8)
        let second = Data("second".utf8)
        let third = Data("third".utf8)

        stream.yield(first)
        stream.yield(second)
        stream.yield(third)
        stream.finish(nil)

        var iterator = stream.receivedBytes.makeAsyncIterator()
        let receivedFirst = try await iterator.next()
        let receivedSecond = try await iterator.next()
        let receivedThird = try await iterator.next()
        let end = try await iterator.next()

        XCTAssertEqual(receivedFirst, first)
        XCTAssertEqual(receivedSecond, second)
        XCTAssertEqual(receivedThird, third)
        XCTAssertNil(end)
    }

    func testInboundStreamIgnoresYieldsAfterFinish() async throws {
        let stream = SSHTmuxControlInboundStream()

        stream.finish(nil)
        stream.yield(Data("late".utf8))

        var iterator = stream.receivedBytes.makeAsyncIterator()
        let end = try await iterator.next()

        XCTAssertNil(end)
    }

    func testInboundStreamFinishesWithFirstError() async {
        enum Failure: Error, Equatable {
            case first
            case second
        }

        let stream = SSHTmuxControlInboundStream()

        stream.finish(Failure.first)
        stream.finish(Failure.second)

        var iterator = stream.receivedBytes.makeAsyncIterator()
        do {
            _ = try await iterator.next()
            XCTFail("expected first finish error")
        } catch let error as Failure {
            XCTAssertEqual(error, .first)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testChannelRequestFailureDescriptionNamesRejectedRequest() {
        XCTAssertEqual(
            String(describing: SSHTmuxControlTransportError.channelRequestFailed(.exec)),
            "SSH exec request failed"
        )
    }

    func testChannelDataRouterForwardsControlProtocolFromItsFirstLine() {
        let router = SSHTmuxControlChannelDataRouter()
        let first = Data("%begin 1791441415 267 0\n".utf8)
        let second = Data("%end 1791441415 267 0\n".utf8)

        XCTAssertEqual(
            router.route(type: .channel, data: first),
            .controlOutput(first, isFirst: true)
        )
        XCTAssertEqual(
            router.route(type: .channel, data: second),
            .controlOutput(second, isFirst: false)
        )

        let diagnostics = router.diagnostics
        XCTAssertEqual(diagnostics?.stdoutByteCount, first.count + second.count)
        XCTAssertEqual(diagnostics?.stderrByteCount, 0)
        XCTAssertEqual(diagnostics?.extendedDataByteCount, 0)
        XCTAssertNil(diagnostics?.startupOutputPreview)
    }

    func testChannelDataRouterKeepsOutputBeforeTheProtocolAsStartupOutput() {
        let router = SSHTmuxControlChannelDataRouter()

        XCTAssertEqual(
            router.route(type: .channel, data: Data("Welcome 100% to the host\nlast ".utf8)),
            .startupOutput
        )
        XCTAssertEqual(
            router.route(type: .channel, data: Data("login\n%begin 1791441415 267 0\n%end".utf8)),
            .controlOutput(Data("%begin 1791441415 267 0\n%end".utf8), isFirst: true)
        )
        XCTAssertEqual(
            router.route(type: .channel, data: Data(" 1791441415 267 0\nlater text\n".utf8)),
            .controlOutput(Data(" 1791441415 267 0\nlater text\n".utf8), isFirst: false)
        )

        XCTAssertEqual(
            router.diagnostics?.startupOutputPreview,
            "Welcome 100% to the host\\x0Alast login\\x0A"
        )
    }

    func testChannelDataRouterFindsTheProtocolAcrossChunkBoundaries() {
        let router = SSHTmuxControlChannelDataRouter()

        XCTAssertEqual(router.route(type: .channel, data: Data("motd\n".utf8)), .startupOutput)
        XCTAssertEqual(
            router.route(type: .channel, data: Data("%begin 1791441415 267 0\n".utf8)),
            .controlOutput(Data("%begin 1791441415 267 0\n".utf8), isFirst: true)
        )
    }

    /// On a pty the shell's stderr arrives on stdout. A line that only starts
    /// with `%` there must not start the protocol: the native parser skips an
    /// unknown `%` line but breaks on the next line that doesn't start with `%`.
    func testChannelDataRouterStartsTheProtocolOnlyAtTmuxsFirstReply() {
        for banner in ["% Welcome\nAuthorized users only\n", "% Welcome\n\n"] {
            let router = SSHTmuxControlChannelDataRouter()
            let reply = Data("%begin 1791441415 267 0\n%end 1791441415 267 0\n".utf8)

            XCTAssertEqual(router.route(type: .channel, data: Data(banner.utf8)), .startupOutput, banner)
            XCTAssertEqual(
                router.route(type: .channel, data: reply),
                .controlOutput(reply, isFirst: true),
                banner
            )
        }
    }

    func testChannelDataRouterHoldsTmuxsFirstReplyUntilItsLineEnds() {
        let router = SSHTmuxControlChannelDataRouter()

        XCTAssertEqual(router.route(type: .channel, data: Data("motd\n%beg".utf8)), .startupOutput)
        XCTAssertEqual(
            router.route(type: .channel, data: Data("in 1791441415 267 0\n%end".utf8)),
            .controlOutput(Data("%begin 1791441415 267 0\n%end".utf8), isFirst: true)
        )
        XCTAssertEqual(router.diagnostics?.startupOutputPreview, "motd\\x0A")
    }

    func testChannelDataRouterKeepsAMalformedReplyGuardAsStartupOutput() {
        let router = SSHTmuxControlChannelDataRouter()

        XCTAssertEqual(router.route(type: .channel, data: Data("%begin now\n".utf8)), .startupOutput)
        XCTAssertEqual(router.route(type: .channel, data: Data("%begin 1 2\n".utf8)), .startupOutput)
        XCTAssertEqual(
            router.route(type: .channel, data: Data("%begin 1791441415 267 0\n".utf8)),
            .controlOutput(Data("%begin 1791441415 267 0\n".utf8), isFirst: true)
        )
    }

    func testStartupMessagesIncludeLauncherOutputOnAPseudoTerminal() {
        let router = SSHTmuxControlChannelDataRouter()
        let notFound = "\(RemoteProgramCommand.notFoundMarker): tmux\r\n"

        XCTAssertEqual(router.route(type: .channel, data: Data(notFound.utf8)), .startupOutput)

        XCTAssertEqual(router.diagnostics?.messages, notFound)
    }

    /// A long startup before the launch's marker, and a wrapper that prints a lot after the shell's line: the
    /// shell's line is still read.
    func testStartupMessagesKeepTheLaunchsLineAroundLongOutput() {
        let router = SSHTmuxControlChannelDataRouter()
        let motd = String(repeating: "welcome to the server\r\n", count: 1_000)
        let launch = "\r\nremux-ready:1\r\n\r\nremux-ready:1\r\nsh: 1: exec: /opt/tools/tmux: Exec format error\r\n"
        let after = String(repeating: "more output from the wrapper\r\n", count: 1_000)

        for chunk in [motd, launch, after] {
            XCTAssertEqual(router.route(type: .channel, data: Data(chunk.utf8)), .startupOutput)
        }

        XCTAssertEqual(
            RemoteProgramFailure(exitStatus: 126, stderr: router.diagnostics?.messages ?? ""),
            .couldNotStart("sh: 1: exec: /opt/tools/tmux: Exec format error")
        )
    }

    func testRawPseudoTerminalRequestUsesRawModes() {
        let request = RemuxSSHExecSession.rawPseudoTerminalRequest
        let expected: SSHTerminalModes = SSHTerminalModes([
            .PARMRK: 0, .ISTRIP: 0, .INLCR: 0, .IGNCR: 0, .ICRNL: 0,
            .IXON: 0, .IXOFF: 0, .IXANY: 0,
            .OPOST: 0, .ONLCR: 0,
            .ECHO: 0, .ECHONL: 0, .ICANON: 0, .ISIG: 0, .IEXTEN: 0,
            .PARENB: 0, .CS8: 1,
        ])

        XCTAssertFalse(request.wantReply)
        XCTAssertEqual(request.terminalModes, expected)
    }

    func testChannelDataRouterCapturesStderrWithoutControlOutput() {
        let router = SSHTmuxControlChannelDataRouter()
        let stderr = Data("tmux: no server running\\n".utf8)

        XCTAssertEqual(router.route(type: .stdErr, data: stderr), .stderr)

        let diagnostics = router.diagnostics
        XCTAssertEqual(diagnostics?.stdoutByteCount, 0)
        XCTAssertEqual(diagnostics?.stderrByteCount, stderr.count)
        XCTAssertEqual(diagnostics?.extendedDataByteCount, 0)
        XCTAssertTrue(diagnostics?.stderrPreview?.contains("tmux: no server running") == true)
    }

    func testChannelDataRouterCapturesUnknownExtendedDataWithoutControlOutput() {
        let router = SSHTmuxControlChannelDataRouter()
        let extended = Data("extended diagnostic\\n".utf8)

        XCTAssertEqual(
            router.route(type: SSHChannelData.DataType(extended: 2), data: extended),
            .extendedData
        )

        let diagnostics = router.diagnostics
        XCTAssertEqual(diagnostics?.stdoutByteCount, 0)
        XCTAssertEqual(diagnostics?.stderrByteCount, 0)
        XCTAssertEqual(diagnostics?.extendedDataByteCount, extended.count)
        XCTAssertTrue(diagnostics?.extendedDataPreview?.contains("extended diagnostic") == true)
    }

    func testStartupDiagnosticsBoundsStderrPreview() {
        let router = SSHTmuxControlChannelDataRouter()
        let stderr = Data(String(repeating: "x", count: 500).utf8)

        XCTAssertEqual(router.route(type: .stdErr, data: stderr), .stderr)

        let diagnostics = router.diagnostics
        XCTAssertEqual(diagnostics?.stderrByteCount, 500)
        XCTAssertLessThanOrEqual(diagnostics?.stderrPreview?.count ?? 0, 260)
    }

    func testTransportFailureDescriptionIncludesBoundedDiagnosticsWhenPresent() {
        let diagnostics = SSHTmuxStartupDiagnostics(
            stdoutByteCount: 0,
            stderrByteCount: 18,
            extendedDataByteCount: 0,
            stderrPreview: "tmux failed",
            extendedDataPreview: nil,
            startupOutputPreview: nil,
            messages: "tmux failed"
        )

        XCTAssertEqual(
            String(describing: SSHTmuxControlTransportError.remoteExit(1)),
            "remoteExit(1)"
        )
        XCTAssertTrue(
            String(describing: SSHTmuxControlTransportError.remoteExit(1, diagnostics: diagnostics))
                .contains("stderr_preview=\"tmux failed\"")
        )
        XCTAssertEqual(
            String(describing: SSHTmuxControlTransportError.channelRequestFailed(.exec)),
            "SSH exec request failed"
        )
        XCTAssertTrue(
            String(describing: SSHTmuxControlTransportError.channelRequestFailed(.exec, diagnostics: diagnostics))
                .contains("stderr_bytes=18")
        )
        XCTAssertFalse(
            String(describing: SSHTmuxControlTransportError.remoteExit(1, diagnostics: diagnostics))
                .contains("stdout_preview")
        )
    }

    func testChannelCompletionReportsRemoteExitWithDiagnosticsOnClose() {
        let diagnostics = SSHTmuxStartupDiagnostics(
            stdoutByteCount: 12,
            stderrByteCount: 18,
            extendedDataByteCount: 0,
            stderrPreview: "tmux failed",
            extendedDataPreview: nil,
            startupOutputPreview: nil,
            messages: "tmux failed"
        )
        let completionState = SSHTmuxControlChannelCompletionState()

        completionState.recordExitStatus(1)

        let completion = completionState.finish(nil, diagnostics: diagnostics)
        guard case .failure(let error as SSHTmuxControlTransportError) = completion else {
            XCTFail("expected transport remote exit failure")
            return
        }

        XCTAssertEqual(
            String(describing: error),
            "remoteExit(1) stdout_bytes=12 stderr_bytes=18 extended_bytes=0 stderr_preview=\"tmux failed\""
        )
        XCTAssertNil(completionState.finish(nil, diagnostics: diagnostics))
    }

    func testChannelCompletionKeepsRequestRejectionAsImmediateFailure() {
        let diagnostics = SSHTmuxStartupDiagnostics(
            stdoutByteCount: 0,
            stderrByteCount: 18,
            extendedDataByteCount: 0,
            stderrPreview: "tmux failed",
            extendedDataPreview: nil,
            startupOutputPreview: nil,
            messages: "tmux failed"
        )
        let completionState = SSHTmuxControlChannelCompletionState()

        let completion = completionState.finish(
            RemuxSSHExecSessionError.requestFailed,
            diagnostics: diagnostics
        )
        guard case .failure(let error as SSHTmuxControlTransportError) = completion else {
            XCTFail("expected transport request failure")
            return
        }

        XCTAssertEqual(
            error,
            SSHTmuxControlTransportError.channelRequestFailed(
                .exec,
                diagnostics: diagnostics
            )
        )
        XCTAssertNil(completionState.finish(nil, diagnostics: diagnostics))
    }

    func testFirstOutputGateKeepsEarlyFailure() throws {
        let promise = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
        let gate = SSHTmuxControlFirstOutputGate(promise: promise)
        let failure = SSHTmuxControlTransportError.remoteExit(1)

        gate.fail(failure)
        gate.succeed()

        XCTAssertThrowsError(try promise.futureResult.wait()) { error in
            XCTAssertEqual(error as? SSHTmuxControlTransportError, failure)
        }
    }

    func testFirstOutputGateIgnoresFinishAfterFirstOutput() throws {
        let promise = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
        let gate = SSHTmuxControlFirstOutputGate(promise: promise)

        gate.succeed()
        gate.fail(SSHTmuxControlTransportError.remoteExit(1))

        XCTAssertNoThrow(try promise.futureResult.wait())
    }

    /// Opening a saved session attaches to it by its exact name, so one that's gone isn't created again.
    func testOpeningASessionAttachesByItsExactName() {
        let command = SSHTmuxControlCommandBuilder.controlSessionCommand(
            tmuxExecutable: "tmux",
            sessionName: "base",
            opening: .attach,
            initialViewport: .default
        )

        XCTAssertTrue(command.contains(#"exec "$resolved" -u -C attach-session -t "=$session"'"#))
        XCTAssertFalse(command.contains("new-session"))
    }

    func testControlSessionCommandDelegatesStartupToPOSIXShell() {
        let command = SSHTmuxControlCommandBuilder.controlSessionCommand(
            tmuxExecutable: "tmux",
            sessionName: "base",
            opening: .create,
            initialViewport: TmuxControlViewport(
                columns: 45,
                rows: 37,
                pixelWidth: 1_190,
                pixelHeight: 2_162
            )
        )

        XCTAssertTrue(command.hasPrefix("exec /bin/sh -c '"))
        XCTAssertTrue(command.contains(#"PATH="${PATH:+$PATH:}\#(RemoteProgramCommand.fallbackPath)""#))
        XCTAssertTrue(command.contains(#"exec "$resolved" -u -C new-session -A -s "$session" -x 45 -y 37'"#))
    }

    func testControlSessionCommandKeepsValuesOutOfLoginShellSyntax() {
        let tmuxExecutable = "/home/owner's tools/tmux"
        let sessionName = "owner's bäse! back\\slash"
        let command = SSHTmuxControlCommandBuilder.controlSessionCommand(
            tmuxExecutable: tmuxExecutable,
            sessionName: sessionName,
            opening: .attach,
            initialViewport: TmuxControlViewport(
                columns: 120,
                rows: 40,
                pixelWidth: 0,
                pixelHeight: 0
            )
        )

        XCTAssertFalse(command.contains(tmuxExecutable))
        XCTAssertFalse(command.contains(sessionName))
        XCTAssertFalse(command.contains("\n"))
        XCTAssertFalse(command.contains("!"))
        XCTAssertTrue(command.hasSuffix(
            " sh \(RemoteShellArgument.octalEncoded(tmuxExecutable)) \(RemoteShellArgument.octalEncoded(sessionName))"
        ))
    }

    func testSendAfterCloseFailsInsteadOfQueueingBytes() async {
        let server = SavedServer(displayName: "Closed Host", host: "example.com", username: "tester")
        let trustedHostStore = TrustedHostStore(
            rootURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
        )
        let transport = SSHTmuxControlTransport(
            configuration: SSHTmuxControlConfiguration(
                host: server.host,
                prepareAuthentication: {
                    SSHPreparedAuthentication { .passwordBased(username: server.username, password: "pw") }
                },
                hostKeyValidator: trustedHostStore.validator(for: server),
                sessionName: "base"
            )
        )

        await transport.close(disposition: .reusable)

        do {
            try await transport.send(Data("opaque outbound bytes".utf8))
            XCTFail("expected closed transport failure")
        } catch let error as SSHTmuxControlTransportError {
            XCTAssertEqual(error, .closed)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    /// The return check, through a relay that can silence the connections it carries while new ones get through: a
    /// connection that stays silent while a spare signs in is closed long before the open deadline, and the next
    /// claim lands on the spare.
    func testConnectionCheckClosesAConnectionSilentThroughASparesSignIn() async throws {
        let checked = try await makeCheckedLoopback()
        let first = try await claimSignedIn(checked)

        checked.relay.stallExisting()
        let start = ContinuousClock.now
        await checked.pool.checkConnections(reason: "test")
        try await waitUntil("the silent connection was left open", timeout: openDeadline) {
            !first.sshRoot.rootChannel.isActive
        }
        let elapsed = ContinuousClock.now - start

        XCTAssertGreaterThanOrEqual(elapsed, RemuxSSHRootService.suspicionDelay)
        XCTAssertLessThan(elapsed, openDeadline / 2, "closed by the open deadline, not on the spare's evidence")
        let second = try await checked.claim()
        XCTAssertFalse(second.sshRoot === first.sshRoot)
        try await waitUntil("the claim didn't ride the spare") {
            await checked.pool.snapshot().entries(for: checked.key).map(\.isSpare) == [true]
        }
        await second.release(.reusable)
        await first.release(.invalidated)
    }

    /// The spare can't get through, but a session's own sign-in does: that sign-in closes the silent connection,
    /// rather than the open deadline.
    func testConsumersSignInClosesASuspectWhoseSpareFailed() async throws {
        let checked = try await makeCheckedLoopback()
        let first = try await claimSignedIn(checked)
        checked.relay.refuseNew()
        checked.relay.stallExisting()
        await checked.pool.checkConnections(reason: "test")
        try await waitUntil("no spare was tried and given up") {
            let entries = await checked.pool.snapshot().entries(for: checked.key)
            return checked.relay.refusedCount == 1 && entries.count == 1 && entries.first?.isSuspect == true
        }
        checked.relay.refuseNew(false)

        let start = ContinuousClock.now
        let second = try await checked.claim()
        try await waitUntil("the session's sign-in left the silent connection open") {
            !first.sshRoot.rootChannel.isActive
        }

        XCTAssertFalse(second.sshRoot === first.sshRoot)
        XCTAssertLessThan(ContinuousClock.now - start, openDeadline / 2)
        await second.release(.reusable)
        await first.release(.invalidated)
    }

    /// A later check (the network changing again) starts a new spare for a suspect whose first spare failed.
    func testLaterCheckStartsANewSpareForASuspect() async throws {
        let checked = try await makeCheckedLoopback()
        let first = try await claimSignedIn(checked)
        checked.relay.refuseNew()
        checked.relay.stallExisting()
        await checked.pool.checkConnections(reason: "test")
        try await waitUntil("no spare was tried and given up") {
            let entries = await checked.pool.snapshot().entries(for: checked.key)
            return checked.relay.refusedCount == 1 && entries.count == 1 && entries.first?.isSuspect == true
        }
        checked.relay.refuseNew(false)

        let start = ContinuousClock.now
        await checked.pool.checkConnections(reason: "test")
        try await waitUntil("the second check left the silent connection open", timeout: openDeadline) {
            !first.sshRoot.rootChannel.isActive
        }

        XCTAssertLessThan(ContinuousClock.now - start, openDeadline / 2)
        try await waitUntil("the second check's spare, signed in, isn't what's left") {
            let entries = await checked.pool.snapshot().entries(for: checked.key)
            return entries.count == 1 && entries[0].isSpare && entries[0].readiness == .ready
        }
        await first.release(.invalidated)
    }

    /// Any byte ends suspicion, not only the probe's answer: with the probe's open held at the server and no spare
    /// allowed, a refused forward is the only thing heard, and the next claim reuses the connection.
    func testAnyByteEndsSuspicionWhileTheProbeWaits() async throws {
        let checked = try await makeCheckedLoopback(sessionConfirmationDelay: .seconds(30))
        let first = try await claimSignedIn(checked)
        checked.relay.refuseNew()
        await checked.pool.checkConnections(reason: "test")
        try await waitUntil("the connection never fell under suspicion, or no spare was tried") {
            let suspect = await checked.pool.snapshot().entries(for: checked.key).first?.isSuspect == true
            return suspect && checked.relay.refusedCount == 1
        }

        // The server refuses forwards at once (it answers only sessions, and holds those).
        let trace = RemuxTransportStartupTrace(flowID: nil)
        _ = try? await first.sshRoot.openDirectTCPIPChannel(
            to: RemuxSSHDirectTCPIPTarget(host: "127.0.0.1", port: 8080),
            originatorAddress: try SocketAddress(ipAddress: "127.0.0.1", port: 0),
            trace: trace,
            channelInitializer: { $0.eventLoop.makeSucceededFuture(()) }
        )
        let entry = await checked.pool.snapshot().entries(for: checked.key).first
        let second = try await checked.claim()

        XCTAssertEqual(entry?.isSuspect, false, "a byte heard didn't end the suspicion")
        XCTAssertTrue(second.sshRoot === first.sshRoot)
        XCTAssertEqual(checked.relay.refusedCount, 1, "the claim tried a sign-in of its own")
        await second.release(.reusable)
        await first.release(.reusable)
    }

    /// A connection retired while a session still uses it (another user gave it back as broken) is judged on return
    /// like any other: silent, it is cut over on its spare's sign-in instead of waiting out the open deadline.
    func testRetiredConnectionSilentOnReturnIsCutOver() async throws {
        let checked = try await makeCheckedLoopback()
        let session = try await claimSignedIn(checked)
        let other = try await checked.claim()
        XCTAssertTrue(other.sshRoot === session.sshRoot)
        await other.release(.invalidated)
        let retired = await checked.pool.snapshot().retiredCount
        XCTAssertEqual(retired, 1, "giving one lease back as broken didn't retire the connection")

        checked.relay.stallExisting()
        let start = ContinuousClock.now
        await checked.pool.checkConnections(reason: "test")
        try await waitUntil("the retired connection was left to the open deadline", timeout: openDeadline) {
            !session.sshRoot.rootChannel.isActive
        }

        XCTAssertLessThan(ContinuousClock.now - start, openDeadline / 2)
        await session.release(.invalidated)
        let left = await checked.pool.snapshot().retiredCount
        XCTAssertEqual(left, 0, "the retired connection outlived its last lease")
    }

    /// A suspect that answers while its spare is still signing in is kept when the spare then signs in: a spare's
    /// sign-in closes only a connection still silent.
    func testSuspectThatAnsweredSurvivesItsSparesSignIn() async throws {
        let checked = try await makeCheckedLoopback()
        let first = try await claimSignedIn(checked)
        checked.server.suspendLaterAuthentication()
        checked.relay.stallExisting()
        await checked.pool.checkConnections(reason: "test")
        try await waitUntil("the connection never fell under suspicion") {
            await checked.pool.snapshot().entries(for: checked.key).first { !$0.isSpare }?.isSuspect == true
        }
        let spareIsHeld = await checked.server.waitForSuspendedAuthentication()
        XCTAssertTrue(spareIsHeld, "the spare's sign-in never reached the server")

        checked.relay.resume()
        try await waitUntil("the answer didn't end the suspicion") {
            await checked.pool.snapshot().entries(for: checked.key).first { !$0.isSpare }?.isSuspect == false
        }
        checked.server.resumeAuthentication()
        try await waitUntil("the spare never signed in") {
            await checked.pool.snapshot().entries(for: checked.key).contains { $0.isSpare && $0.readiness == .ready }
        }

        XCTAssertTrue(first.sshRoot.rootChannel.isActive, "the spare's sign-in closed a connection that had answered")
        let second = try await checked.claim()
        XCTAssertTrue(second.sshRoot === first.sshRoot)
        await second.release(.reusable)
        await first.release(.reusable)
    }

    /// A connection that answers after falling under suspicion, while no spare could sign in, is kept: it takes
    /// consumers again, and the next claim lands on it.
    func testConnectionCheckKeepsAConnectionThatAnswersLate() async throws {
        let checked = try await makeCheckedLoopback()
        let first = try await claimSignedIn(checked)

        // Which comes first, the late answer or a spare's sign-in, is a race; with no spare, only the answer decides.
        checked.relay.refuseNew()
        checked.relay.stall()
        await checked.pool.checkConnections(reason: "test")
        try await waitUntil("the silent connection never fell under suspicion") {
            await checked.pool.snapshot().entries(for: checked.key).first { !$0.isSpare }?.isSuspect == true
        }
        checked.relay.resume()
        try await waitUntil("the answer didn't clear the suspicion", timeout: openDeadline) {
            await checked.pool.snapshot().entries(for: checked.key).first { !$0.isSpare }?.isSuspect == false
        }

        XCTAssertTrue(first.sshRoot.rootChannel.isActive, "a connection that answered was closed")
        let second = try await checked.claim()
        XCTAssertTrue(second.sshRoot === first.sshRoot)
        await second.release(.reusable)
        await first.release(.reusable)
    }

    /// The server confirms a forward only once it reaches the forward's target; a slow target leaves the
    /// connection, and the sessions and transfers on it, alone.
    func testSlowForwardLeavesTheConnectionOpen() async throws {
        let server = try await SSHPublicKeyLiveTestServer.start(
            username: "remux",
            directTCPIPConfirmationDelay: .seconds(12)
        )
        defer { server.stop() }
        let loopback = makeLoopbackSession(port: server.port)
        try loopback.trustedHostStore.trustHostKey(loopback.challenge(for: server))
        let pool = RemuxSSHRootService()
        addTeardownBlock { await pool.closeAllConnectionsForTesting() }
        let trace = RemuxTransportStartupTrace(flowID: nil)
        let claim = try await pool.claimRoot(
            for: loopback.key,
            configuration: makeLoopbackConfiguration(loopback).sshRootConfiguration,
            trace: trace
        )
        let root = claim.sshRoot

        let forward = try await root.openDirectTCPIPChannel(
            to: RemuxSSHDirectTCPIPTarget(host: "127.0.0.1", port: 8080),
            originatorAddress: try SocketAddress(ipAddress: "127.0.0.1", port: 0),
            trace: trace,
            channelInitializer: { $0.eventLoop.makeSucceededFuture(()) }
        )

        XCTAssertTrue(root.rootChannel.isActive, "a slow forward closed the connection")
        let session = try await root.openSessionChannel(trace: trace)
        XCTAssertTrue(session.isActive)
        session.close(promise: nil)
        forward.close(promise: nil)
        await claim.release(.reusable)
    }

    /// A lookup never hands out an attempt that already failed, even before the pool's own observer of that attempt
    /// has removed it.
    func testSSHRootServiceLookupReplacesAFailedAttemptAtOnce() async throws {
        let server = try await SSHPublicKeyLiveTestServer.start(username: "remux", suspendAuthentication: true)
        defer { server.stop() }
        let loopback = makeLoopbackSession(port: server.port)
        try loopback.trustedHostStore.trustHostKey(loopback.challenge(for: server))
        let pool = RemuxSSHRootService()
        addTeardownBlock { await pool.closeAllConnectionsForTesting() }
        let failed = RemuxSSHRootAttempt { throw SSHTmuxControlTransportError.closed }
        _ = try? await failed.task.value
        let generation = await pool.insertEntryForTesting(for: loopback.key, readiness: .connecting, attempt: failed)

        let prepared = await pool.preparedRoot(
            for: loopback.key,
            configuration: makeLoopbackConfiguration(loopback).sshRootConfiguration,
            trace: RemuxTransportStartupTrace(flowID: nil)
        )

        // The server holds the replacement's authentication, so it is still the pool's entry.
        let entry = await pool.snapshot().entry(for: loopback.key)
        XCTAssertNotNil(entry)
        XCTAssertNotEqual(entry?.generation, generation, "the lookup reused the failed attempt")
        XCTAssertFalse(prepared.isFinished)
        let isSuspended = await server.waitForSuspendedAuthentication()
        XCTAssertTrue(isSuspended)
        server.failSuspendedAuthentication()
        await prepared.cancelAndCleanup()
    }

    /// An attempt still in progress is the current one: a lookup joins it instead of starting another.
    func testSSHRootServiceLookupJoinsAnAttemptInProgress() async {
        let pool = RemuxSSHRootService()
        addTeardownBlock { await pool.closeAllConnectionsForTesting() }
        let key = makeSSHRootKey()
        let generation = await pool.insertEntryForTesting(for: key, readiness: .connecting)

        let prepared = await pool.preparedRoot(
            for: key,
            configuration: makeRefusedRootConfiguration(),
            trace: RemuxTransportStartupTrace(flowID: nil)
        )

        let joinedGeneration = await pool.snapshot().entry(for: key)?.generation
        XCTAssertEqual(joinedGeneration, generation)
        XCTAssertFalse(prepared.isFinished)
        await prepared.cancelAndCleanup()
    }

    /// The prepared connection failed on the host key before the user trusted it. Opening the session makes one
    /// current attempt, which gets as far as starting tmux, instead of replaying that failure.
    func testStartRetriesAPreparationThatFailedBeforeTheHostKeyWasTrusted() async throws {
        let server = try await SSHPublicKeyLiveTestServer.start(username: "remux")
        defer { server.stop() }
        let loopback = makeLoopbackSession(port: server.port)
        let pool = RemuxSSHRootService()
        addTeardownBlock { await pool.closeAllConnectionsForTesting() }
        let transport = makeLoopbackTransport(loopback, pool: pool)

        await transport.prepare()
        try await waitUntilPoolForgets(loopback.key, in: pool)
        try loopback.trustedHostStore.trustHostKey(loopback.challenge(for: server))

        do {
            try await transport.start(initialViewport: nil)
            XCTFail("the test server doesn't run tmux, so start should fail after the exec")
        } catch {
            XCTAssertNil(error as? TrustedHostStoreError, "start replayed the failure from before the trust: \(error)")
        }
        await transport.close(disposition: .invalidated)
        XCTAssertEqual(server.recordedRoots.opened.count, 2)
        XCTAssertEqual(server.recordedRoots.execRequestCount, 1)
    }

    /// A preparation still authenticating when the session opened is the session's own attempt: its failure is
    /// shown, with no second attempt.
    func testStartKeepsTheFailureOfAPreparationStillInProgress() async throws {
        let server = try await SSHPublicKeyLiveTestServer.start(username: "remux", suspendAuthentication: true)
        defer { server.stop() }
        let loopback = makeLoopbackSession(port: server.port)
        try loopback.trustedHostStore.trustHostKey(loopback.challenge(for: server))
        let pool = RemuxSSHRootService()
        addTeardownBlock { await pool.closeAllConnectionsForTesting() }
        let transport = makeLoopbackTransport(loopback, pool: pool)

        await transport.prepare()
        let isSuspended = await server.waitForSuspendedAuthentication()
        XCTAssertTrue(isSuspended)
        let start = Task { try await transport.start(initialViewport: nil) }
        try await waitUntil("start adopted the preparation") { await transport.hasStartedForTesting }
        server.failSuspendedAuthentication()

        do {
            try await start.value
            XCTFail("the authentication was refused, so start should fail")
        } catch {}
        await transport.close(disposition: .invalidated)
        XCTAssertEqual(server.recordedRoots.opened.count, 1)
    }

    /// The prepared connection authenticated, then the server closed it before the session opened. Opening the
    /// session makes one current attempt instead of failing on the closed connection.
    func testStartReplacesAPreparedConnectionThatClosedBeforeTheOpen() async throws {
        let server = try await SSHPublicKeyLiveTestServer.start(username: "remux")
        defer { server.stop() }
        let loopback = makeLoopbackSession(port: server.port)
        try loopback.trustedHostStore.trustHostKey(loopback.challenge(for: server))
        let pool = RemuxSSHRootService()
        addTeardownBlock { await pool.closeAllConnectionsForTesting() }
        let transport = makeLoopbackTransport(loopback, pool: pool)

        await transport.prepare()
        try await waitUntil("the preparation authenticated") {
            await pool.snapshot().entry(for: loopback.key)?.readiness == .ready
        }
        server.closeClientConnections()
        try await waitUntilPoolForgets(loopback.key, in: pool)

        do {
            try await transport.start(initialViewport: nil)
            XCTFail("the test server doesn't run tmux, so start should fail after the exec")
        } catch {
            XCTAssertNotEqual(error as? SSHTmuxControlTransportError, .stalePreparedConnection)
        }
        await transport.close(disposition: .invalidated)
        XCTAssertEqual(server.recordedRoots.opened.count, 2)
        XCTAssertEqual(server.recordedRoots.execRequestCount, 1)
    }

    private struct LoopbackSession {
        let server: SavedServer
        let trustedHostStore: TrustedHostStore
        let key: RemuxSSHRootKey

        func challenge(for testServer: SSHPublicKeyLiveTestServer) -> SSHHostKeyTrustChallenge {
            SSHHostKeyTrustChallenge(
                kind: .unknown,
                serverID: server.id,
                host: server.host,
                trustedKeyType: nil,
                trustedOpenSSHPublicKey: nil,
                receivedKeyType: testServer.hostKeyType,
                receivedOpenSSHPublicKey: testServer.openSSHPublicKey
            )
        }
    }

    private func makeLoopbackSession(port: Int) -> LoopbackSession {
        let id = UUID()
        let server = SavedServer(
            id: id,
            displayName: "loopback",
            host: "127.0.0.1",
            port: port,
            username: "remux",
            identityID: id
        )
        let trustedHostRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("SSHTmuxControlTransportTests-\(id)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: trustedHostRoot) }
        let target = SessionTarget(
            server: server,
            workspace: SavedWorkspace(serverID: id, sessionName: "base"),
            sshAuth: makePasswordAuth(server: server, password: "pw")
        )
        return LoopbackSession(
            server: server,
            trustedHostStore: TrustedHostStore(rootURL: trustedHostRoot),
            key: RemuxSSHRootKey(target: target, purpose: .interactive)
        )
    }

    private func makeLoopbackTransport(
        _ loopback: LoopbackSession,
        pool: RemuxSSHRootService
    ) -> SSHTmuxControlTransport {
        SSHTmuxControlTransport(configuration: makeLoopbackConfiguration(loopback), sshRootService: pool)
    }

    private func makeLoopbackConfiguration(_ loopback: LoopbackSession) -> SSHTmuxControlConfiguration {
        SSHTmuxControlConfiguration(
            host: loopback.server.host,
            port: loopback.server.port,
            prepareAuthentication: { SSHPreparedAuthentication { .passwordBased(username: "remux", password: "pw") } },
            hostKeyValidator: loopback.trustedHostStore.validator(for: loopback.server),
            connectTimeout: .seconds(5),
            controlNoResponseTimeout: .milliseconds(300),
            sessionName: "base",
            sshRootKey: loopback.key
        )
    }

    /// Nothing listens on port 1, so an attempt there fails right away.
    private func makeRefusedRootConfiguration() -> RemuxSSHRootConfiguration {
        let server = SavedServer(displayName: "refused", host: "127.0.0.1", port: 1, username: "tester")
        let trustedHostStore = TrustedHostStore(
            rootURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
        )
        return RemuxSSHRootConfiguration(
            host: server.host,
            port: server.port,
            prepareAuthentication: { SSHPreparedAuthentication { .passwordBased(username: "tester", password: "pw") } },
            hostKeyValidator: trustedHostStore.validator(for: server),
            connectTimeout: .seconds(2)
        )
    }

    private var openDeadline: Duration { .nanoseconds(RemuxSSHRoot.channelOpenDeadline.nanoseconds) }

    private struct CheckedLoopback {
        let pool: RemuxSSHRootService
        let server: SSHPublicKeyLiveTestServer
        let relay: SSHPoolLiveRelay
        let key: RemuxSSHRootKey
        let configuration: RemuxSSHRootConfiguration

        func claim() async throws -> RemuxSSHClaimedRoot {
            try await pool.claimRoot(
                for: key,
                configuration: configuration,
                trace: RemuxTransportStartupTrace(flowID: nil)
            )
        }
    }

    /// The first claim, once the pool has marked its connection ready: a check probes only ready connections.
    private func claimSignedIn(_ checked: CheckedLoopback) async throws -> RemuxSSHClaimedRoot {
        let claim = try await checked.claim()
        try await waitUntil("the pool never marked the connection ready") {
            await checked.pool.snapshot().entry(for: checked.key)?.readiness == .ready
        }
        return claim
    }

    /// A pool whose connections reach the in-process server through a relay the test can silence.
    private func makeCheckedLoopback(sessionConfirmationDelay: TimeAmount? = nil) async throws -> CheckedLoopback {
        let server = try await SSHPublicKeyLiveTestServer.start(
            username: "remux",
            sessionConfirmationDelay: sessionConfirmationDelay
        )
        addTeardownBlock { server.stop() }
        let relay = try await SSHPoolLiveRelay.start(host: "127.0.0.1", port: server.port)
        addTeardownBlock { relay.close() }
        let loopback = makeLoopbackSession(port: relay.port)
        try loopback.trustedHostStore.trustHostKey(loopback.challenge(for: server))
        let pool = RemuxSSHRootService()
        addTeardownBlock { await pool.closeAllConnectionsForTesting() }
        return CheckedLoopback(
            pool: pool,
            server: server,
            relay: relay,
            key: loopback.key,
            configuration: makeLoopbackConfiguration(loopback).sshRootConfiguration
        )
    }

    /// The pool drops an entry once its observer has seen the attempt fail or the root close.
    private func waitUntilPoolForgets(_ key: RemuxSSHRootKey, in pool: RemuxSSHRootService) async throws {
        try await waitUntil("the pool still has the entry") {
            await pool.snapshot().entry(for: key) == nil
        }
    }

    private func waitUntil(
        _ message: String,
        timeout: Duration = .seconds(5),
        condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func makeSSHRootKey(
        serverID: SavedServer.ID = UUID(),
        host: String = "server.example.com",
        port: Int = 22,
        username: String = "tester",
        password: String = "pw",
        purpose: RemuxSSHConnectionPurpose = .interactive
    ) -> RemuxSSHRootKey {
        let server = SavedServer(
            id: serverID,
            displayName: host,
            host: host,
            port: port,
            username: username
        )
        let workspace = SavedWorkspace(serverID: server.id, sessionName: "base")
        return RemuxSSHRootKey(
            target: SessionTarget(
                server: server,
                workspace: workspace,
                sshAuth: makePasswordAuth(
                    server: server,
                    username: username,
                    password: password
                )
            ),
            purpose: purpose
        )
    }

    private func makePasswordAuth(
        server: SavedServer,
        username: String? = nil,
        password: String
    ) -> ResolvedSSHAuth {
        .password(
            username: username ?? server.username,
            password: password,
            identityID: server.identityID,
            displayLabel: server.displayName
        )
    }
}

private actor LateSFTPOpenCleanupRecorder {
    private var recordedValues: [Int] = []

    func record(_ value: Int) {
        recordedValues.append(value)
    }

    func values() -> [Int] {
        recordedValues
    }
}

private actor SFTPTimeoutRecorder {
    private(set) var didInvalidate = false

    func recordInvalidation() {
        didInvalidate = true
    }
}

private actor SFTPLeaseTeardownRecorder {
    private(set) var childCloseCount = 0
    private(set) var isChildCloseFinished = false
    private(set) var rootDispositions: [RemuxSSHRootLeaseDisposition] = []
    private var childCloseContinuation: CheckedContinuation<Void, Never>?
    private var childCloseStartWaiters: [CheckedContinuation<Void, Never>] = []

    func closeChild() async {
        childCloseCount += 1
        let waiters = childCloseStartWaiters
        childCloseStartWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }

        await withCheckedContinuation { continuation in
            childCloseContinuation = continuation
        }
        isChildCloseFinished = true
    }

    func waitForChildCloseToStart() async {
        guard childCloseCount == 0 else { return }
        await withCheckedContinuation { continuation in
            childCloseStartWaiters.append(continuation)
        }
    }

    func releaseRoot(_ disposition: RemuxSSHRootLeaseDisposition) {
        rootDispositions.append(disposition)
    }

    func finishChildClose() {
        childCloseContinuation?.resume()
        childCloseContinuation = nil
    }
}
