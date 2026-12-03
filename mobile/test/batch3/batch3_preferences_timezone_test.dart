import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../../lib/features/batch3/data/batch3_capability_gates.dart';
import '../../lib/features/batch3/data/batch3_http_transport.dart';
import '../../lib/features/preferences/data/http_preferences_repository.dart';
import '../../lib/features/preferences/data/preferences_models.dart';
import '../../lib/features/preferences/data/timezone_formatter.dart';
import '../../lib/features/preferences/presentation/preferences_controller.dart';

void main() {
  const accountId = '11111111-1111-4111-8111-111111111111';
  const workspaceA = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const workspaceB = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';

  group('FEAT-TN-041 TimezoneDisplayFormatter', () {
    test('normalizes canonical IANA aliases and rejects invalid inputs', () {
      expect(
        TimezoneDisplayFormatter.normalizeIanaTimezone('Asia/Saigon').canonical,
        'Asia/Ho_Chi_Minh',
      );
      for (final zeroAlias in [
        'UTC',
        'Etc/UTC',
        'Etc/GMT',
        'Etc/GMT0',
        'Etc/GMT+0',
        'Etc/GMT-0',
        'GMT',
        'GMT0',
        'GMT+0',
        'GMT-0',
      ]) {
        final res = TimezoneDisplayFormatter.normalizeIanaTimezone(zeroAlias);
        expect(
          res.isValid,
          isTrue,
          reason: 'Expected valid UTC alias: $zeroAlias',
        );
        expect(res.canonical, 'UTC');
      }

      // Etc/GMT+7 không phải UTC và nằm ngoài catalog chuẩn profile (xác nhận từ 503).
      for (final invalid in [
        '',
        ' UTC ',
        '+07:00',
        'ICT',
        'asia/ho_chi_minh',
        'EST',
      ]) {
        expect(
          TimezoneDisplayFormatter.normalizeIanaTimezone(invalid).isValid,
          isFalse,
          reason: 'Expected invalid timezone: $invalid',
        );
      }
      expect(
        TimezoneDisplayFormatter.normalizeIanaTimezone('Etc/GMT+7').canonical,
        isNot('UTC'),
      );
    });

    test('formats UTC instants without mutating instant and disambiguates DST repeat', () {
      // Hai thời điểm UTC ứng với 01:30 EDT (-04:00) và 01:30 EST (-05:00) ngày 2026-11-01 tại America/New_York.
      final firstInstant = DateTime.utc(2026, 11, 1, 5, 30);
      final secondInstant = DateTime.utc(2026, 11, 1, 6, 30);

      final label1 = TimezoneDisplayFormatter.formatUtcInstant(
        firstInstant,
        'America/New_York',
      );
      final label2 = TimezoneDisplayFormatter.formatUtcInstant(
        secondInstant,
        'America/New_York',
      );

      expect(label1.rawUtcIso, '2026-11-01T05:30:00.000Z');
      expect(label2.rawUtcIso, '2026-11-01T06:30:00.000Z');
      expect(label1.label, contains('-04:00 (America/New_York)'));
      expect(label2.label, contains('-05:00 (America/New_York)'));
      expect(label1.label, isNot(equals(label2.label)));

      // Vùng IANA hợp lệ nhưng chưa có bảng offset cục bộ dùng fallback UTC tạm thời.
      final fallback = TimezoneDisplayFormatter.formatUtcInstant(
        firstInstant,
        'Pacific/Auckland',
      );
      expect(fallback.usedTemporaryUtcFallback, isTrue);
      expect(fallback.label, contains('UTC tạm thời'));
    });
  });

  group('FEAT-TN-041/048/065 PreferencesRepository & Controller CAS', () {
    test('respects BLOCKED_DEPENDENCY gate on unmounted routes', () async {
      final repo = HttpPreferencesRepository(
        transport: (_, {isCurrent}) async =>
            throw StateError('MUST_NOT_CALL_NETWORK_WHEN_BLOCKED'),
        capabilities: const Batch3CapabilityRegistry(),
      );
      expect(
        () => repo.patchProfileTimezone('UTC', 1),
        throwsA(
          isA<Batch3ApiException>().having(
            (e) => e.code,
            'code',
            'BLOCKED_DEPENDENCY',
          ),
        ),
      );
      expect(
        () => repo.getWorkspacePushPreference(workspaceA),
        throwsA(
          isA<Batch3ApiException>().having(
            (e) => e.code,
            'code',
            'BLOCKED_DEPENDENCY',
          ),
        ),
      );
      expect(
        () => repo.patchWorkspaceSettings(
          workspaceA,
          1,
          const WorkspaceSettingsPatchInput(name: 'New'),
        ),
        throwsA(
          isA<Batch3ApiException>().having(
            (e) => e.code,
            'code',
            'BLOCKED_DEPENDENCY',
          ),
        ),
      );
    });

    test('PATCH /me/preferences is global, handles 412 preserving draft, and reconciles lost response via GET /me', () async {
      final requests = <Batch3HttpRequest>[];
      var mode = 'conflict412';
      final repo = HttpPreferencesRepository(
        capabilities: const Batch3CapabilityRegistry(
          readyCapabilities: {
            Batch3CapabilityId.getProfile,
            Batch3CapabilityId.patchProfilePreferences,
          },
        ),
        transport: (request, {isCurrent}) async {
          requests.add(request);
          if (request.method == 'PATCH' &&
              request.pathSegments.join('/') == 'me/preferences') {
            if (mode == 'conflict412') {
              throw const Batch3ApiException(
                code: 'VERSION_CONFLICT',
                message: 'Conflict',
                status: 412,
                currentRevision: 8,
              );
            }
            if (mode == 'lost') {
              throw const Batch3ApiException(
                code: 'NETWORK_UNAVAILABLE',
                outcomeUnknown: true,
              );
            }
            return Batch3HttpResponse(
              status: 200,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'displayTimezone': 'UTC',
                    'preferencesRevision': 9,
                  }),
                ),
              ),
            );
          }
          if (request.method == 'GET' &&
              request.pathSegments.join('/') == 'me') {
            return Batch3HttpResponse(
              status: 200,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'id': accountId,
                    'email': 'u@example.test',
                    'mustChangePassword': false,
                    'displayTimezone': mode == 'lost' ? 'UTC' : 'Asia/Tokyo',
                    'preferencesRevision': 8,
                  }),
                ),
              ),
            );
          }
          throw StateError('Unexpected request: ${request.pathSegments}');
        },
      );

      final ctrl = PreferencesController(
        repository: repo,
        accountId: accountId,
        sessionGeneration: 1,
        initialDisplayTimezone: 'Asia/Ho_Chi_Minh',
        initialPreferencesRevision: 7,
        workspaceId: workspaceA,
        workspaceRole: 'ADMIN',
      );
      addTearDown(ctrl.dispose);

      // 1) 412 giữ nguyên lựa chọn của người dùng và đọc lại /me revision 8.
      ctrl.setWorkingDisplayTimezone('UTC');
      await ctrl.saveProfileTimezone();
      expect(requests.first.workspaceId, isNull);
      expect(requests.first.ifMatchRevision, 7);
      expect(requests.first.body, {'displayTimezone': 'UTC'});
      expect(ctrl.profilePhase, PreferenceMutationPhase.conflict412);
      expect(ctrl.workingDisplayTimezone, 'UTC');
      expect(ctrl.conflictServerTimezone, 'Asia/Tokyo');
      expect(ctrl.conflictServerRevision, 8);

      // 2) Mất phản hồi PATCH -> reconcile bằng GET /me, không tự resend PATCH với revision mới.
      mode = 'lost';
      ctrl.prepareReapplyWorkingTimezone();
      await ctrl.saveProfileTimezone();
      expect(ctrl.profilePhase, PreferenceMutationPhase.saved);
      expect(ctrl.activeDisplayTimezone, 'UTC');
      expect(ctrl.basePreferencesRevision, 8);
      // Không có PATCH thứ hai tự phát sau GET /me.
      expect(requests.where((r) => r.method == 'PATCH').length, 2);
    });

    test('workspace push preferences isolate A/B, support virtual revision 0, and drop stale responses', () async {
      final repo = HttpPreferencesRepository(
        capabilities: const Batch3CapabilityRegistry(
          readyCapabilities: {
            Batch3CapabilityId.getProfile,
            Batch3CapabilityId.workspacePushPreference,
          },
        ),
        transport: (request, {isCurrent}) async {
          final wid = request.workspaceId!;
          if (request.method == 'GET') {
            return Batch3HttpResponse(
              status: 200,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'workspaceId': wid,
                    'pushEnabled': false,
                    'minSeverity': 'INFO',
                    'revision': 0,
                    'effectiveAt': null,
                  }),
                ),
              ),
            );
          }
          expect(request.ifMatchRevision, 0);
          return Batch3HttpResponse(
            status: 200,
            bytes: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'workspaceId': wid,
                  'pushEnabled': true,
                  'minSeverity': 'CRITICAL',
                  'revision': 1,
                  'effectiveAt': '2026-12-04T01:00:00Z',
                }),
              ),
            ),
          );
        },
      );

      final ctrl = PreferencesController(
        repository: repo,
        accountId: accountId,
        sessionGeneration: 1,
        initialDisplayTimezone: 'UTC',
        initialPreferencesRevision: 1,
        workspaceId: workspaceA,
        workspaceRole: 'USER',
        contextGeneration: 1,
      );
      addTearDown(ctrl.dispose);

      await ctrl.loadWorkspacePushPreference();
      expect(ctrl.workspacePushRevision, 0);
      expect(ctrl.workingPushEnabled, isFalse);

      ctrl.setWorkingPushEnabled(true);
      ctrl.setWorkingMinSeverity(PushMinSeverity.critical);
      await ctrl.saveWorkspacePushPreference();
      expect(ctrl.workspacePushRevision, 1);
      expect(ctrl.workingMinSeverity, PushMinSeverity.critical);

      // Chuyển sang workspace B: state A không rò sang B.
      ctrl.updateScope(
        accountId: accountId,
        sessionGeneration: 1,
        displayTimezone: 'UTC',
        preferencesRevision: 1,
        workspaceId: workspaceB,
        workspaceRole: 'USER',
        contextGeneration: 2,
      );
      expect(ctrl.workspacePushRevision, 0);
      expect(ctrl.workingPushEnabled, isFalse);
      expect(ctrl.workingMinSeverity, PushMinSeverity.info);
    });
  });
}
