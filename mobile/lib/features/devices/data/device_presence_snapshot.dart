import '../../../core/validation/batch_wire.dart';
import '../../auth/data/workspace_transport.dart';
import 'device_detail_snapshot.dart';

/// Kết quả kiểm tra điều kiện sẵn sàng điều khiển theo bằng chứng presence v2 (`589`).
enum PresenceClockEligibility {
  ready,
  missingSnapshot,
  transportNotSynced,
  snapshotRefetchRequired,
  clockInvalidated,
  v1DisplayOnly,
  clockNotSynced,
  lifecycleNotActive,
  maintenanceBlocked,
  connectivityNotOnline,
  credentialNotActive,
  lastSeenStale,
  accessDenied,
  streamNotWritable;

  /// Diễn giải lý do chặn sang thông điệp tiếng Việt an toàn, không lộ token nội bộ.
  String? get blockMessage => switch (this) {
    PresenceClockEligibility.ready => null,
    PresenceClockEligibility.missingSnapshot =>
      'Chưa có snapshot presence có thẩm quyền từ máy chủ.',
    PresenceClockEligibility.transportNotSynced =>
      'Đang đồng bộ hoặc mất kết nối realtime — tạm khóa điều khiển.',
    PresenceClockEligibility.snapshotRefetchRequired =>
      'Đang đồng bộ lại snapshot presence sau thay đổi hoặc thiếu chuỗi.',
    PresenceClockEligibility.clockInvalidated => 'Bằng chứng đồng hồ đã mất hiệu lực sau sự kiện realtime — đang đọc lại presence.',
    PresenceClockEligibility.v1DisplayOnly => 'Presence v1 chỉ hỗ trợ hiển thị; cần endpoint presence v2 có clockStatus SYNCED.',
    PresenceClockEligibility.clockNotSynced =>
      'Đồng hồ thiết bị chưa xác nhận đồng bộ chính xác (SYNCED).',
    PresenceClockEligibility.lifecycleNotActive =>
      'Thiết bị chưa ở trạng thái vòng đời ACTIVE.',
    PresenceClockEligibility.maintenanceBlocked =>
      'Thiết bị đang bảo trì OTA — tạm khóa điều khiển.',
    PresenceClockEligibility.connectivityNotOnline =>
      'Thiết bị không ở trạng thái ONLINE — tạm khóa điều khiển.',
    PresenceClockEligibility.credentialNotActive =>
      'Chứng chỉ thiết bị chưa ở trạng thái ACTIVE.',
    PresenceClockEligibility.lastSeenStale =>
      'Tín hiệu lastSeen ngoài cửa sổ tươi 0..30 giây tính theo snapshotTime.',
    PresenceClockEligibility.accessDenied =>
      'Không còn quyền điều khiển thiết bị trong workspace hiện tại.',
    PresenceClockEligibility.streamNotWritable =>
      'Stream hoặc actuator này chỉ cho phép đọc (READ), không cho ghi lệnh.',
  };
}

/// Kết quả áp dụng snapshot `/devices/{id}/presence` vào máy trạng thái fenced.
enum PresenceSnapshotOutcome {
  applied,
  staleContextIgnored,
  foreignRejected,
  staleVersionIgnored,
  staleTimestampIgnored,
}

/// Kết quả xử lý frame `device.presence.changed` v1 trên WebSocket.
enum PresenceWsOutcome {
  applied,
  duplicateDropped,
  staleRevisionDropped,
  gapRefetchRequired,
  inconsistentRefetchRequired,
  refetchPendingDropped,
  transportNotReady,
  staleContextRejected,
  foreignScopeRejected,
}

/// Snapshot từ `GET /api/v1/devices/{id}/presence` (`no-store`, v1 hoặc v2 mang `clockStatus`).
final class DevicePresenceSnapshot {
  /// Khởi tạo snapshot đã kiểm hợp đồng closed-key; giữ đồng hồ đơn điệu lúc nhận phản hồi.
  /// Input
  /// Param: workspaceId — UUID workspace sở hữu thiết bị.
  /// Param: deviceId — UUID thiết bị nguồn.
  /// Param: lifecycle — vòng đời thiết bị tại thời điểm snapshot.
  /// Param: connectivity — kết nối tại thời điểm snapshot.
  /// Param: lastSeen — mốc lần cuối thấy thiết bị UTC (nullable).
  /// Param: presenceVersion — số thứ tự không âm (`>= 0`; 0 hợp lệ ở chuỗi chuyển đổi đầu).
  /// Param: snapshotTime — mốc thời gian máy chủ tạo snapshot (UTC).
  /// Param: hasClockProjection — true với payload v2 có trường `clockStatus`, false với v1 display-only.
  /// Param: clockStatus — chuỗi opaque nullable (chỉ exact `'SYNCED'` mới mở khóa điều khiển).
  /// Param: capturedElapsed — mốc `Stopwatch.elapsed` đơn điệu ghi nhận ngay khi nhận snapshot.
  const DevicePresenceSnapshot({
    required this.workspaceId,
    required this.deviceId,
    required this.lifecycle,
    required this.connectivity,
    required this.lastSeen,
    required this.presenceVersion,
    required this.snapshotTime,
    required this.hasClockProjection,
    required this.clockStatus,
    required this.capturedElapsed,
  });

  final String workspaceId;
  final String deviceId;
  final DeviceLifecycle lifecycle;
  final DeviceConnectivity connectivity;
  final String? lastSeen;
  final int presenceVersion;
  final String snapshotTime;
  final bool hasClockProjection;
  final String? clockStatus;
  final Duration capturedElapsed;

  static const _v1Keys = <String>{
    'workspaceId',
    'deviceId',
    'lifecycle',
    'connectivity',
    'lastSeen',
    'presenceVersion',
    'snapshotTime',
  };

  static const _v2Keys = <String>{..._v1Keys, 'clockStatus'};

  /// Giải mã payload `/devices/{id}/presence` nghiêm ngặt: không nhận `schemaVersion` hay khóa lạ.
  /// Input
  /// Param: raw — đối tượng JSON đã giải mã từ HTTP response.
  /// Param: capturedElapsed — đồng hồ đơn điệu tại thời điểm nhận phản hồi để đo 0..30s không phụ thuộc giờ OS.
  /// Output: `DevicePresenceSnapshot` v1 display-only hoặc v2 có `clockStatus`.
  /// Errors: ném `FormatException('INVALID_PRESENCE_SNAPSHOT')` nếu thiếu/dư field hoặc sai định dạng.
  factory DevicePresenceSnapshot.fromJson(
    Object? raw, {
    required Duration capturedElapsed,
  }) {
    final map = wireObject(raw);
    if (map.containsKey('schemaVersion')) {
      throw const FormatException('INVALID_PRESENCE_SNAPSHOT');
    }
    final bool hasClockProjection;
    if (map.keys.length == _v2Keys.length && map.keys.every(_v2Keys.contains)) {
      hasClockProjection = true;
    } else if (map.keys.length == _v1Keys.length &&
        map.keys.every(_v1Keys.contains)) {
      hasClockProjection = false;
    } else {
      throw const FormatException('INVALID_PRESENCE_SNAPSHOT');
    }

    String? clockStatus;
    if (hasClockProjection) {
      final rawClock = map['clockStatus'];
      if (rawClock != null && (rawClock is! String || rawClock.isEmpty)) {
        throw const FormatException('INVALID_PRESENCE_SNAPSHOT');
      }
      clockStatus = rawClock as String?;
    }

    final lifecycle = wireEnum({
      'REGISTERED': DeviceLifecycle.registered,
      'ACTIVE': DeviceLifecycle.active,
      'SUSPENDED': DeviceLifecycle.suspended,
      'ARCHIVED': DeviceLifecycle.archived,
    }, map['lifecycle']);

    final connectivity = wireEnum({
      'ONLINE': DeviceConnectivity.online,
      'OFFLINE': DeviceConnectivity.offline,
      'UNKNOWN': DeviceConnectivity.unknown,
    }, map['connectivity']);

    return DevicePresenceSnapshot(
      workspaceId: wireUuid(map['workspaceId']),
      deviceId: wireUuid(map['deviceId']),
      lifecycle: lifecycle,
      connectivity: connectivity,
      lastSeen: wireOptionalUtc(map['lastSeen']),
      presenceVersion: wireInt(map['presenceVersion'], min: 0),
      snapshotTime: wireUtc(map['snapshotTime']),
      hasClockProjection: hasClockProjection,
      clockStatus: clockStatus,
      capturedElapsed: capturedElapsed,
    );
  }

  /// Output: chỉ trả `true` khi là payload v2 và `clockStatus` khớp chính xác `'SYNCED'`.
  bool get isExactClockSynced => hasClockProjection && clockStatus == 'SYNCED';

  /// Tính tuổi `lastSeen` theo công thức `(snapshotTime - lastSeen) + elapsed_monotonic`.
  /// Input
  /// Param: currentElapsed — `Stopwatch.elapsed` hiện tại (không dùng wall-clock OS).
  /// Output: độ tuổi hiệu lực nếu `lastSeen != null` và hiệu `snapshotTime - lastSeen` không âm; null nếu thiếu/âm.
  Duration? effectiveLastSeenAgeAt(Duration currentElapsed) {
    final seen = lastSeen;
    if (seen == null) return null;
    final serverBaseAge = _strictUtcDifference(snapshotTime, seen);
    if (serverBaseAge == null || serverBaseAge.isNegative) {
      return null;
    }
    final monotonicDelta = currentElapsed - capturedElapsed;
    if (monotonicDelta.isNegative) {
      return null;
    }
    return serverBaseAge + monotonicDelta;
  }

  /// Kiểm tra `lastSeen` có nằm trong cửa sổ tươi `0..30s` theo đồng hồ đơn điệu.
  /// Input
  /// Param: currentElapsed — mốc `Stopwatch.elapsed` hiện tại.
  /// Output: `true` chỉ khi tuổi hiệu lực nằm trong đoạn đóng `[0, 30s]`.
  bool isLastSeenFreshAt(Duration currentElapsed) {
    final age = effectiveLastSeenAgeAt(currentElapsed);
    if (age == null) return false;
    return !age.isNegative && age <= const Duration(seconds: 30);
  }

  /// Tính thời gian còn lại trước khi cửa sổ `0..30s` hết hạn để lên lịch khóa UI tự động.
  /// Input
  /// Param: currentElapsed — mốc `Stopwatch.elapsed` hiện tại.
  /// Output: `Duration` dương nếu còn trong 0..30s; `Duration.zero` hoặc `null` nếu đã hết hạn.
  Duration? remainingFreshWindowAt(Duration currentElapsed) {
    final age = effectiveLastSeenAgeAt(currentElapsed);
    if (age == null || age.isNegative) return null;
    final remaining = const Duration(seconds: 30) - age;
    return remaining.isNegative ? Duration.zero : remaining;
  }
}

/// Máy trạng thái bất biến điều phối presence v2 + WS v1 theo ngữ cảnh và hàng rào sequence.
final class DevicePresenceGateState {
  /// Tạo trạng thái ban đầu (chưa sẵn sàng điều khiển) cho đúng một `(authGeneration, workspaceId, deviceId)`.
  const DevicePresenceGateState({
    required this.authGeneration,
    required this.workspaceId,
    required this.deviceId,
    this.recoveryGeneration = 0,
    this.wsReady = false,
    this.appliedVersion,
    this.highestObservedRevision,
    this.snapshotTime,
    this.snapshot,
    this.clockSnapshotInvalidated = true,
    this.requiresSnapshotRefetch = true,
    this.seenEventIds = const [],
  });

  final int authGeneration;
  final String workspaceId;
  final String deviceId;
  final int recoveryGeneration;
  final bool wsReady;
  final int? appliedVersion;
  final int? highestObservedRevision;
  final String? snapshotTime;
  final DevicePresenceSnapshot? snapshot;
  final bool clockSnapshotInvalidated;
  final bool requiresSnapshotRefetch;
  final List<String> seenEventIds;

  static const _maxSeenEvents = 64;

  /// Xóa sạch trạng thái sẵn sàng đồng hồ khi đổi context, background/resume, reconnect hoặc lỗi fetch.
  /// Input
  /// Param: nextWsReady — trạng thái WS mới sau khi dọn (mặc định giữ `wsReady` hiện tại).
  /// Param: bumpRecoveryGeneration — tăng thế hệ recovery để loại mọi fetch cũ đang in-flight.
  /// Param: requireRefetch — yêu cầu đọc lại snapshot mới trước khi mở lại điều khiển.
  /// Output: `DevicePresenceGateState` ở trạng thái fail-closed.
  DevicePresenceGateState clearReadiness({
    bool? nextWsReady,
    bool bumpRecoveryGeneration = false,
    bool requireRefetch = true,
  }) => DevicePresenceGateState(
    authGeneration: authGeneration,
    workspaceId: workspaceId,
    deviceId: deviceId,
    recoveryGeneration: bumpRecoveryGeneration
        ? recoveryGeneration + 1
        : recoveryGeneration,
    wsReady: nextWsReady ?? wsReady,
    appliedVersion: appliedVersion,
    highestObservedRevision: highestObservedRevision,
    snapshotTime: snapshotTime,
    snapshot: snapshot,
    clockSnapshotInvalidated: true,
    requiresSnapshotRefetch: requireRefetch,
    seenEventIds: seenEventIds,
  );

  /// Đặt lại hoàn toàn khi đổi tài khoản, đổi workspace hoặc đổi thiết bị; hủy mọi fetch/sequence cũ.
  /// Input
  /// Param: authGeneration — thế hệ phiên xác thực mới.
  /// Param: workspaceId — UUID workspace mới.
  /// Param: deviceId — UUID thiết bị mục tiêu.
  /// Output: state sạch hoàn toàn không còn vết tích phiên trước.
  DevicePresenceGateState resetContext({
    required int authGeneration,
    required String workspaceId,
    required String deviceId,
  }) => DevicePresenceGateState(
    authGeneration: authGeneration,
    workspaceId: workspaceId,
    deviceId: deviceId,
    recoveryGeneration: recoveryGeneration + 1,
  );

  /// Cập nhật trạng thái sẵn sàng WS; nếu ngắt kết nối thì xóa luôn readiness điều khiển.
  /// Input
  /// Param: ready — true chỉ sau khi WS authenticated và subscribe ACK xong.
  /// Output: state đã cập nhật trạng thái transport và rào fail-closed nếu mất kết nối.
  DevicePresenceGateState withWsReady(bool ready) {
    if (ready) {
      return DevicePresenceGateState(
        authGeneration: authGeneration,
        workspaceId: workspaceId,
        deviceId: deviceId,
        recoveryGeneration: recoveryGeneration,
        wsReady: true,
        appliedVersion: appliedVersion,
        highestObservedRevision: highestObservedRevision,
        snapshotTime: snapshotTime,
        snapshot: snapshot,
        clockSnapshotInvalidated: clockSnapshotInvalidated,
        requiresSnapshotRefetch: requiresSnapshotRefetch,
        seenEventIds: seenEventIds,
      );
    }
    if (!wsReady) return this;
    return clearReadiness(nextWsReady: false, bumpRecoveryGeneration: true);
  }

  /// Áp dụng snapshot `/devices/{id}/presence` đã parse nếu đúng ngữ cảnh, thế hệ recovery và sequence cao nhất.
  /// Input
  /// Param: incoming — snapshot mới nhận từ HTTP no-store.
  /// Param: fetchAuthGeneration — `authGeneration` lúc khởi tạo request.
  /// Param: fetchWorkspaceId — `workspaceId` lúc khởi tạo request.
  /// Param: fetchDeviceId — `deviceId` lúc khởi tạo request.
  /// Param: fetchRecoveryGeneration — `recoveryGeneration` lúc khởi tạo request.
  /// Output: record gồm `outcome` và `state` mới (hoặc giữ nguyên khi phản hồi đã lỗi thời).
  ({PresenceSnapshotOutcome outcome, DevicePresenceGateState state})
  applySnapshot(
    DevicePresenceSnapshot incoming, {
    required int fetchAuthGeneration,
    required String fetchWorkspaceId,
    required String fetchDeviceId,
    required int fetchRecoveryGeneration,
  }) {
    if (fetchAuthGeneration != authGeneration ||
        !sameWireId(fetchWorkspaceId, workspaceId) ||
        !sameWireId(fetchDeviceId, deviceId) ||
        fetchRecoveryGeneration != recoveryGeneration) {
      return (
        outcome: PresenceSnapshotOutcome.staleContextIgnored,
        state: this,
      );
    }
    if (!sameWireId(incoming.workspaceId, workspaceId) ||
        !sameWireId(incoming.deviceId, deviceId)) {
      return (outcome: PresenceSnapshotOutcome.foreignRejected, state: this);
    }
    final minRequired = _maxRevision(appliedVersion, highestObservedRevision);
    if (minRequired != null && incoming.presenceVersion < minRequired) {
      return (
        outcome: PresenceSnapshotOutcome.staleVersionIgnored,
        state: this,
      );
    }
    if (appliedVersion != null &&
        incoming.presenceVersion == appliedVersion &&
        snapshotTime != null &&
        compareStrictUtcTimestamps(incoming.snapshotTime, snapshotTime!) < 0) {
      return (
        outcome: PresenceSnapshotOutcome.staleTimestampIgnored,
        state: this,
      );
    }
    return (
      outcome: PresenceSnapshotOutcome.applied,
      state: DevicePresenceGateState(
        authGeneration: authGeneration,
        workspaceId: workspaceId,
        deviceId: deviceId,
        recoveryGeneration: recoveryGeneration,
        wsReady: wsReady,
        appliedVersion: incoming.presenceVersion,
        highestObservedRevision: _maxRevision(
          highestObservedRevision,
          incoming.presenceVersion,
        ),
        snapshotTime: incoming.snapshotTime,
        snapshot: incoming,
        clockSnapshotInvalidated: false,
        requiresSnapshotRefetch: false,
        seenEventIds: seenEventIds,
      ),
    );
  }

  /// Xử lý chuyển đổi presence WS v1: mọi transition hợp lệ hoặc gap đều xóa hiệu lực clock để đọc lại snapshot.
  /// Input
  /// Param: eventAuthGeneration — authGeneration hiện hành của WS controller.
  /// Param: eventWorkspaceId — workspaceId trong frame WS.
  /// Param: eventDeviceId — resourceId thiết bị trong frame WS.
  /// Param: eventId — UUID duy nhất của sự kiện để chống lặp.
  /// Param: revision — số sequence presence trên frame WS.
  /// Param: to — trạng thái connectivity mới từ frame (nếu có).
  /// Param: from — trạng thái connectivity cũ từ frame để phát hiện lệch trạng thái.
  /// Param: lastSeenUtc — mốc `lastSeen` mới từ frame (nếu có).
  /// Output: quyết định có giữ/lọc hay kích hoạt refetch snapshot có gộp nhịp (`coalesced`).
  ({
    PresenceWsOutcome outcome,
    bool shouldRefetchSnapshot,
    DevicePresenceGateState state,
  })
  applyWsTransition({
    required int eventAuthGeneration,
    required String eventWorkspaceId,
    required String eventDeviceId,
    required String eventId,
    required int revision,
    DeviceConnectivity? from,
    DeviceConnectivity? to,
    String? lastSeenUtc,
  }) {
    if (eventAuthGeneration != authGeneration) {
      return (
        outcome: PresenceWsOutcome.staleContextRejected,
        shouldRefetchSnapshot: false,
        state: this,
      );
    }
    if (!sameWireId(eventWorkspaceId, workspaceId) ||
        !sameWireId(eventDeviceId, deviceId)) {
      return (
        outcome: PresenceWsOutcome.foreignScopeRejected,
        shouldRefetchSnapshot: false,
        state: this,
      );
    }
    if (!wsReady) {
      return (
        outcome: PresenceWsOutcome.transportNotReady,
        shouldRefetchSnapshot: false,
        state: this,
      );
    }
    if (seenEventIds.any((seen) => sameWireId(seen, eventId))) {
      return (
        outcome: PresenceWsOutcome.duplicateDropped,
        shouldRefetchSnapshot: false,
        state: this,
      );
    }
    final currentSnapshot = snapshot;
    if (appliedVersion == null ||
        currentSnapshot == null ||
        requiresSnapshotRefetch) {
      return (
        outcome: PresenceWsOutcome.refetchPendingDropped,
        shouldRefetchSnapshot: true,
        state: DevicePresenceGateState(
          authGeneration: authGeneration,
          workspaceId: workspaceId,
          deviceId: deviceId,
          recoveryGeneration: recoveryGeneration,
          wsReady: wsReady,
          appliedVersion: appliedVersion,
          highestObservedRevision: _maxRevision(
            highestObservedRevision,
            revision,
          ),
          snapshotTime: snapshotTime,
          snapshot: currentSnapshot,
          clockSnapshotInvalidated: true,
          requiresSnapshotRefetch: true,
          seenEventIds: seenEventIds,
        ),
      );
    }
    if (revision <= appliedVersion!) {
      return (
        outcome: PresenceWsOutcome.staleRevisionDropped,
        shouldRefetchSnapshot: false,
        state: this,
      );
    }
    if (revision > appliedVersion! + 1) {
      return (
        outcome: PresenceWsOutcome.gapRefetchRequired,
        shouldRefetchSnapshot: true,
        state: DevicePresenceGateState(
          authGeneration: authGeneration,
          workspaceId: workspaceId,
          deviceId: deviceId,
          recoveryGeneration: recoveryGeneration,
          wsReady: wsReady,
          appliedVersion: appliedVersion,
          highestObservedRevision: _maxRevision(
            highestObservedRevision,
            revision,
          ),
          snapshotTime: snapshotTime,
          snapshot: currentSnapshot,
          clockSnapshotInvalidated: true,
          requiresSnapshotRefetch: true,
          seenEventIds: seenEventIds,
        ),
      );
    }
    if (from != null && from != currentSnapshot.connectivity) {
      return (
        outcome: PresenceWsOutcome.inconsistentRefetchRequired,
        shouldRefetchSnapshot: true,
        state: DevicePresenceGateState(
          authGeneration: authGeneration,
          workspaceId: workspaceId,
          deviceId: deviceId,
          recoveryGeneration: recoveryGeneration,
          wsReady: wsReady,
          appliedVersion: appliedVersion,
          highestObservedRevision: _maxRevision(
            highestObservedRevision,
            revision,
          ),
          snapshotTime: snapshotTime,
          snapshot: currentSnapshot,
          clockSnapshotInvalidated: true,
          requiresSnapshotRefetch: true,
          seenEventIds: seenEventIds,
        ),
      );
    }

    final updatedSeen = [
      ...seenEventIds,
      eventId,
    ].reversed.take(_maxSeenEvents).toList().reversed.toList(growable: false);
    final updatedSnapshot = DevicePresenceSnapshot(
      workspaceId: currentSnapshot.workspaceId,
      deviceId: currentSnapshot.deviceId,
      lifecycle: currentSnapshot.lifecycle,
      connectivity: to ?? currentSnapshot.connectivity,
      lastSeen: lastSeenUtc ?? currentSnapshot.lastSeen,
      presenceVersion: revision,
      snapshotTime: currentSnapshot.snapshotTime,
      hasClockProjection: currentSnapshot.hasClockProjection,
      clockStatus: currentSnapshot.clockStatus,
      capturedElapsed: currentSnapshot.capturedElapsed,
    );
    return (
      outcome: PresenceWsOutcome.applied,
      shouldRefetchSnapshot: true,
      state: DevicePresenceGateState(
        authGeneration: authGeneration,
        workspaceId: workspaceId,
        deviceId: deviceId,
        recoveryGeneration: recoveryGeneration,
        wsReady: wsReady,
        appliedVersion: revision,
        highestObservedRevision: _maxRevision(
          highestObservedRevision,
          revision,
        ),
        snapshotTime: snapshotTime,
        snapshot: updatedSnapshot,
        // Frame WS v1 không mang clockStatus -> xóa ngay readiness đồng hồ cho tới khi snapshot mới về,
        // nhưng không đặt requiresSnapshotRefetch để chuỗi sequence 2 -> 3 -> gap 4 vẫn phân biệt chính xác.
        clockSnapshotInvalidated: true,
        requiresSnapshotRefetch: false,
        seenEventIds: updatedSeen,
      ),
    );
  }

  /// Đánh giá fail-closed toàn bộ điều kiện cho phép gửi lệnh điều khiển từ presence v2 và guard thiết bị.
  /// Input
  /// Param: currentElapsed — `Stopwatch.elapsed` hiện tại để đo 0..30s đơn điệu.
  /// Param: hasWriteAccess — người dùng có quyền điều khiển thiết bị trong workspace hiện hành.
  /// Param: isWritableCapability — actuator/stream mục tiêu hỗ trợ ghi (`WRITE`/`READ_WRITE`).
  /// Param: credentialStatus — trạng thái chứng chỉ thiết bị từ detail DTO.
  /// Param: maintenanceOverride — bảo trì cập nhật mới nhất từ detail DTO (nếu có).
  /// Param: lifecycleOverride — vòng đời cập nhật mới nhất từ detail DTO (nếu có).
  /// Param: connectivityOverride — kết nối cập nhật mới nhất từ detail DTO (nếu có).
  /// Output: mã `PresenceClockEligibility` (chỉ `ready` mới cho phép mở/gửi POST).
  PresenceClockEligibility evaluateControlReadiness({
    required Duration currentElapsed,
    bool hasWriteAccess = true,
    bool isWritableCapability = true,
    DeviceCredentialStatus credentialStatus = DeviceCredentialStatus.active,
    DeviceMaintenance? maintenanceOverride,
    DeviceLifecycle? lifecycleOverride,
    DeviceConnectivity? connectivityOverride,
  }) {
    if (!hasWriteAccess) return PresenceClockEligibility.accessDenied;
    if (!isWritableCapability)
      return PresenceClockEligibility.streamNotWritable;
    if (!wsReady) return PresenceClockEligibility.transportNotSynced;
    final snap = snapshot;
    if (snap == null) return PresenceClockEligibility.missingSnapshot;
    if (requiresSnapshotRefetch) {
      return PresenceClockEligibility.snapshotRefetchRequired;
    }
    if (clockSnapshotInvalidated) {
      return PresenceClockEligibility.clockInvalidated;
    }
    final lifecycle = lifecycleOverride ?? snap.lifecycle;
    if (lifecycle != DeviceLifecycle.active) {
      return PresenceClockEligibility.lifecycleNotActive;
    }
    if ((maintenanceOverride ?? DeviceMaintenance.none) ==
        DeviceMaintenance.ota) {
      return PresenceClockEligibility.maintenanceBlocked;
    }
    if (credentialStatus != DeviceCredentialStatus.active) {
      return PresenceClockEligibility.credentialNotActive;
    }
    final connectivity = connectivityOverride ?? snap.connectivity;
    if (connectivity != DeviceConnectivity.online) {
      return PresenceClockEligibility.connectivityNotOnline;
    }
    if (!snap.hasClockProjection) {
      return PresenceClockEligibility.v1DisplayOnly;
    }
    if (!snap.isExactClockSynced) {
      return PresenceClockEligibility.clockNotSynced;
    }
    if (!snap.isLastSeenFreshAt(currentElapsed)) {
      return PresenceClockEligibility.lastSeenStale;
    }
    return PresenceClockEligibility.ready;
  }
}

/// Đọc snapshot `/devices/{id}/presence` (`Cache-Control: no-store`, không qua ReadCache RAM).
/// Input
/// Param: transport — HTTP transport đã gắn scope workspace và bearer session.
/// Param: workspaceId — UUID workspace hiện hành.
/// Param: deviceId — UUID thiết bị cần lấy snapshot presence.
/// Param: clock — đồng hồ đơn điệu dùng đóng dấu `capturedElapsed` (mặc định tạo/truyền từ state).
/// Output: `DevicePresenceSnapshot` đã parse strict v1/v2.
Future<DevicePresenceSnapshot> fetchDevicePresenceSnapshot(
  WorkspaceTransport transport,
  String workspaceId,
  String deviceId, {
  Stopwatch? clock,
}) async {
  final response = await transport(
    workspaceId,
    WorkspaceRequest([
      'devices',
      wireUuid(deviceId),
      'presence',
    ], method: 'GET'),
  );
  final elapsed = clock?.elapsed ?? Duration.zero;
  return DevicePresenceSnapshot.fromJson(
    response.json,
    capturedElapsed: elapsed,
  );
}

/// So sánh chính xác hai timestamp UTC (kể cả phần lẻ tới nanosecond, tránh làm tròn DateTime Dart).
/// Input
/// Param: left — chuỗi UTC RFC3339 đã chuẩn hóa bằng `wireUtc`.
/// Param: right — chuỗi UTC RFC3339 đã chuẩn hóa bằng `wireUtc`.
/// Output: `< 0` nếu left < right, `0` nếu bằng nhau, `> 0` nếu left > right.
int compareStrictUtcTimestamps(String left, String right) {
  final a = _splitUtc(left);
  final b = _splitUtc(right);
  final secCmp = a.epochSeconds.compareTo(b.epochSeconds);
  if (secCmp != 0) return secCmp;
  return a.nanos.compareTo(b.nanos);
}

Duration? _strictUtcDifference(String laterUtc, String earlierUtc) {
  final a = _splitUtc(laterUtc);
  final b = _splitUtc(earlierUtc);
  final secDiff = a.epochSeconds - b.epochSeconds;
  final nanoDiff = a.nanos - b.nanos;
  final totalMicros = secDiff * 1000000 + (nanoDiff ~/ 1000);
  return Duration(microseconds: totalMicros);
}

({int epochSeconds, int nanos}) _splitUtc(String utc) {
  final parsed = DateTime.parse(utc);
  final wholeSeconds =
      (parsed.millisecondsSinceEpoch - parsed.millisecond) ~/ 1000;
  final dot = utc.indexOf('.');
  var nanos = 0;
  if (dot != -1) {
    final frac = utc.substring(dot + 1, utc.length - 1).padRight(9, '0');
    nanos = int.parse(frac.substring(0, 9));
  }
  return (epochSeconds: wholeSeconds, nanos: nanos);
}

int? _maxRevision(int? a, int? b) {
  if (a == null) return b;
  if (b == null) return a;
  return a >= b ? a : b;
}
