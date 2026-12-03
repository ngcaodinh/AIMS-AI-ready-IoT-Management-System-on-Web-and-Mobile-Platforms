import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../lib/features/devices/data/device_detail_snapshot.dart';
import '../../lib/features/devices/data/device_realtime_client.dart';

/// Nạp fixture JSON từ thư mục `contracts/` tính từ thư mục `mobile/`.
/// Input
/// Param: relativePath — đường dẫn tương đối từ thư mục gốc repo.
/// Output: đối tượng JSON đã decode.
Map<String, dynamic> loadContractJson(String relativePath) =>
    jsonDecode(File('../$relativePath').readAsStringSync())
        as Map<String, dynamic>;

/// Tạo payload `DeviceDetailDTO` hợp lệ dùng cho các test biên và kiểm soát điều khiển.
/// Input
/// Param: overrides — các trường cần ghi đè theo từng kịch bản.
/// Output: bản sao JSON map sạch không chứa secret.
Map<String, Object?> sampleDetailPayload([
  Map<String, Object?> overrides = const {},
]) => {
  'id': '00000000-0000-4000-8000-000000000006',
  'workspaceId': '00000000-0000-4000-8000-000000000001',
  'ownerId': '00000000-0000-4000-8000-000000000005',
  'templateVersionId': '00000000-0000-4000-8000-000000000003',
  'serial': 'synthetic-room-001',
  'name': 'Room device',
  'model': 'SYNTHETIC-ROOM',
  'room': 'Lab 101',
  'tags': ['indoor'],
  'lifecycle': 'ACTIVE',
  'connectivity': 'ONLINE',
  'lastSeen': '2026-11-27T05:10:00Z',
  'firmwareVersion': '1.2.3',
  'firmwareDigest': null,
  'hardwareRevision': 'rev-a',
  'credentialStatus': 'ACTIVE',
  'maintenance': 'NONE',
  'capabilities': [
    {'type': 'SET_VALUE', 'stream': 'fan', 'safeValue': false},
  ],
  'revision': 7,
  'createdAt': '2026-11-27T05:00:00Z',
  'updatedAt': '2026-11-27T05:00:00Z',
  'templateSnapshot': {
    'id': '00000000-0000-4000-8000-000000000003',
    'schemaVersion': 1,
    'model': 'SYNTHETIC-ROOM',
    'streams': [
      {
        'key': 'temperature',
        'type': 'NUMBER',
        'channelKind': 'TELEMETRY',
        'direction': 'READ',
        'unit': 'C',
        'min': -20,
        'max': 100,
      },
      {
        'key': 'fan',
        'type': 'BOOLEAN',
        'channelKind': 'STATE',
        'direction': 'READ_WRITE',
        'default': true,
      },
    ],
    'commands': [
      {'type': 'SET_VALUE', 'stream': 'fan', 'safeValue': false},
    ],
  },
  'snapshotAt': '2026-11-27T05:10:05Z',
  ...overrides,
};

/// Kiểm contract DTO chi tiết thiết bị, pin bất biến, ngưỡng stale 15s và quy tắc điều khiển FEAT-TN-010.
void main() {
  test(
    'parses tracked device-detail.v1.json 200 scenarios and pinned template',

    /// Đối chiếu trực tiếp fixture hợp đồng `device-detail.v1.json` để đảm bảo không lệch wire.
    () {
      final fixture = loadContractJson(
        'contracts/fixtures/api/device-detail.v1.json',
      );
      final scenarios = fixture['scenarios'] as List<dynamic>;
      var parsed200 = 0;
      for (final raw in scenarios) {
        final scenario = raw as Map<String, dynamic>;
        final response = scenario['response'] as Map<String, dynamic>;
        if (response['status'] != 200) continue;
        final dto = DeviceDetailSnapshot.fromJson(response['body']);
        expect(dto.templateSnapshot.id, dto.templateVersionId);
        expect(dto.templateSnapshot.model, dto.model);
        expect(dto.capabilities.length, dto.templateSnapshot.commands.length);
        parsed200++;
      }
      expect(parsed200, 2);
    },
  );

  test(
    'parses tracked realtime-ticket and device-presence WS fixtures and rejects malformed WS frames',

    /// Kiểm tra ticket 64 hex và danh sách `rejectedWsFrames` trong `device-presence-changed.v1.json`.
    () {
      final ticketFixture = loadContractJson(
        'contracts/fixtures/auth/realtime-ticket-scenarios.json',
      );
      final ticketScenarios = ticketFixture['scenarios'] as List<dynamic>;
      final webTicket = ticketScenarios.firstWhere(
        /// Chọn đúng scenario cấp ticket 201 để kiểm schema response.
        /// Input
        /// Param: item — phần tử scenario trong fixture realtime ticket.
        (item) => (item as Map<String, dynamic>)['id'] == 'RT-TICKET-WEB-201',
      );
      final ticketBody =
          ((webTicket as Map<String, dynamic>)['response']
              as Map<String, dynamic>)['body'];
      final ticket = RealtimeTicketResponse.fromJson(ticketBody);
      expect(ticket.ticket.length, 64);

      final presenceFixture = loadContractJson(
        'contracts/fixtures/messaging/device-presence-changed.v1.json',
      );
      final scenarios = presenceFixture['scenarios'] as List<dynamic>;
      final validFrame =
          (scenarios.first as Map<String, dynamic>)['wsFrame']
              as Map<String, dynamic>;
      final parsedFrame = RealtimeEventFrame.fromJson(validFrame);
      expect(parsedFrame.revision, 2);
      expect(parsedFrame.connectivityTo, DeviceConnectivity.offline);

      final rejectedFrames =
          presenceFixture['rejectedWsFrames'] as List<dynamic>;
      for (final raw in rejectedFrames) {
        final rejected = raw as Map<String, dynamic>;
        expect(
          /// Mọi frame sai hợp đồng (newline, sai UTC, revision 0, thừa field) phải ném FormatException.
          () => RealtimeEventFrame.fromJson(rejected['frame']),
          throwsA(isA<FormatException>()),
          reason: 'Should reject ${rejected['id']}',
        );
      }
    },
  );

  test(
    'rejects secret canary fields, unknown keys, and mismatched templateVersionId',

    /// Không cho phép secret hoặc bản chiếu template lệch `templateVersionId` lọt vào UI.
    () {
      for (final forbidden in ['password', 'token', 'clientId', 'apiSecret']) {
        expect(
          /// Phát hiện mọi key cấm ở cấp gốc hoặc lồng nhau.
          () => DeviceDetailSnapshot.fromJson(
            sampleDetailPayload({forbidden: 'leak-canary'}),
          ),
          throwsA(isA<FormatException>()),
        );
      }
      expect(
        /// Từ chối trường ngoài hợp đồng (`additionalProperties: false`).
        () => DeviceDetailSnapshot.fromJson(
          sampleDetailPayload({'unexpectedField': true}),
        ),
        throwsA(isA<FormatException>()),
      );
      expect(
        /// Từ chối `templateSnapshot.id` không khớp `templateVersionId`.
        () => DeviceDetailSnapshot.fromJson(
          sampleDetailPayload({
            'templateVersionId': '00000000-0000-4000-8000-000000000099',
          }),
        ),
        throwsA(isA<FormatException>()),
      );
    },
  );

  test(
    'evaluates truthful control eligibility and 15s stale threshold',

    /// Kiểm tra đủ các guard OTA, OFFLINE, UNKNOWN, PROVISIONING, realtime disconnected và 15s stale.
    () {
      final fresh = DeviceDetailSnapshot.fromJson(sampleDetailPayload());
      expect(fresh.isLastSeenStale, isFalse);

      final stale = DeviceDetailSnapshot.fromJson(
        sampleDetailPayload({
          'lastSeen': '2026-11-27T05:09:44Z',
          'snapshotAt': '2026-11-27T05:10:00Z',
        }),
      );
      expect(stale.isLastSeenStale, isTrue);

      final ota = DeviceDetailSnapshot.fromJson(
        sampleDetailPayload({'maintenance': 'OTA'}),
      );
      expect(
        evaluateDeviceControlEligibility(
          ota,
          workspaceOperational: true,
          realtimeAuthenticated: true,
        ).blockReason,
        DeviceControlBlockReason.otaMaintenance,
      );

      final unknown = DeviceDetailSnapshot.fromJson(
        sampleDetailPayload({'connectivity': 'UNKNOWN'}),
      );
      expect(
        evaluateDeviceControlEligibility(
          unknown,
          workspaceOperational: true,
          realtimeAuthenticated: true,
        ).blockReason,
        DeviceControlBlockReason.connectivityNotOnline,
      );

      final provisioning = DeviceDetailSnapshot.fromJson(
        sampleDetailPayload({'credentialStatus': 'PROVISIONING'}),
      );
      expect(
        evaluateDeviceControlEligibility(
          provisioning,
          workspaceOperational: true,
          realtimeAuthenticated: true,
        ).blockReason,
        DeviceControlBlockReason.credentialNotActive,
      );

      expect(
        evaluateDeviceControlEligibility(
          fresh,
          workspaceOperational: true,
          realtimeAuthenticated: false,
        ).blockReason,
        DeviceControlBlockReason.realtimeNotSynced,
      );

      final unmergedCommandApi = evaluateDeviceControlEligibility(
        fresh,
        workspaceOperational: true,
        realtimeAuthenticated: true,
      );
      expect(unmergedCommandApi.canSendCommand, isFalse);
      expect(
        unmergedCommandApi.blockReason,
        DeviceControlBlockReason.commandDispatchUnavailable,
      );
    },
  );

  test('PR29-004: kiem tra do dai name, model va stream unit theo Unicode code point (runes)', () {
    // Ky tu ngoai BMP (U+1F600): 1 code point nhung chiem 2 UTF-16 code unit trong String.length.
    final hundredEmoji = List.filled(100, '😀').join();
    final hundredOneEmoji = List.filled(101, '😀').join();
    final thirtyTwoEmoji = List.filled(32, '😀').join();
    final thirtyThreeEmoji = List.filled(33, '😀').join();
    final sixtyFourEmoji = List.filled(64, '😀').join();
    final sixtyFiveEmoji = List.filled(65, '😀').join();

    expect(hundredEmoji.runes.length, 100);
    expect(hundredEmoji.length, 200);
    expect(thirtyTwoEmoji.runes.length, 32);
    expect(thirtyTwoEmoji.length, 64);

    final validBoundary = DeviceDetailSnapshot.fromJson(
      sampleDetailPayload({
        'name': hundredEmoji,
        'model': sixtyFourEmoji,
        'templateSnapshot': {
          'id': '00000000-0000-4000-8000-000000000003',
          'schemaVersion': 1,
          'model': sixtyFourEmoji,
          'streams': [
            {
              'key': 'temperature',
              'type': 'NUMBER',
              'channelKind': 'TELEMETRY',
              'direction': 'READ',
              'unit': thirtyTwoEmoji,
              'min': -20,
              'max': 100,
            },
          ],
          'commands': <Object?>[],
        },
      }),
    );
    expect(validBoundary.name, hundredEmoji);
    expect(validBoundary.templateSnapshot.streams.single.unit, thirtyTwoEmoji);

    expect(
      () => DeviceDetailSnapshot.fromJson(
        sampleDetailPayload({'name': hundredOneEmoji}),
      ),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => DeviceDetailSnapshot.fromJson(
        sampleDetailPayload({'model': sixtyFiveEmoji}),
      ),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => DeviceDetailSnapshot.fromJson(
        sampleDetailPayload({
          'templateSnapshot': {
            'id': '00000000-0000-4000-8000-000000000003',
            'schemaVersion': 1,
            'model': 'SYNTHETIC-ROOM',
            'streams': [
              {
                'key': 'temperature',
                'type': 'NUMBER',
                'channelKind': 'TELEMETRY',
                'direction': 'READ',
                'unit': thirtyThreeEmoji,
              },
            ],
            'commands': <Object?>[],
          },
        }),
      ),
      throwsA(isA<FormatException>()),
    );
  });
}
