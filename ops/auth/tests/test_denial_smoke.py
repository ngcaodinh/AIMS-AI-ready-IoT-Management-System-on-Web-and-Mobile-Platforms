"""Kiểm tra denial-smoke opt-in bằng transport giả, không mở kết nối mạng."""

import io
import json
import sys
import unittest
import urllib.error
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

AUTH_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(AUTH_ROOT))
import run_integrated_lab as integrated


def _error(code='RESOURCE_NOT_FOUND', extra=None, details=None):
    value = {
        'error': {
            'code': code,
            'message': 'generic error',
            'details': {} if details is None else details,
            'correlationId': str(uuid4()),
        },
    }
    if extra:
        value.update(extra)
    return value


class FakeResponse:
    def __init__(self, status, value):
        self.status = status
        self.body = json.dumps(value).encode('utf-8')

    def __enter__(self):
        return self

    def __exit__(self, *_args):
        return False

    def getcode(self):
        return self.status

    def read(self, size=-1):
        if size < 0:
            return self.body
        return self.body[:size]


class FakeDenialOpener:
    def __init__(self, fixture):
        self.fixture = fixture
        self.calls = []
        self.actors_by_email = {
            fixture['adminEmail']: ('initiator', fixture['adminUserId']),
            fixture['bAdminEmail']: ('b-admin', fixture['bAdminUserId']),
            fixture['noninitiatorEmail']: ('noninitiator', fixture['noninitiatorUserId']),
        }
        self.device = {
            'id': fixture['pollDeviceId'],
            'workspaceId': fixture['workspaceId'],
            'ownerId': fixture['adminUserId'],
            'serial': fixture['pollDeviceSerial'],
            'templateVersionId': fixture['templateVersionId'],
            'lifecycle': 'REGISTERED',
            'connectivity': 'UNKNOWN',
            'credentialStatus': 'PROVISIONING',
        }

    @staticmethod
    def _header(request, name):
        target = name.lower()
        return next((value for key, value in request.header_items()
                     if key.lower() == target), None)

    def _response(self, request, status, value):
        response = FakeResponse(status, value)
        if status >= 400:
            raise urllib.error.HTTPError(
                request.full_url, status, 'synthetic response', {}, io.BytesIO(response.body)
            )
        return response

    def open(self, request, timeout):
        self.assert_local(request.full_url)
        method = request.get_method()
        path = request.full_url.removeprefix('http://127.0.0.1:3000')
        if method == 'POST' and path == '/api/v1/auth/login':
            body = json.loads(request.data)
            actor, user_id = self.actors_by_email[body['email']]
            token = 'synthetic-token-' + actor
            self.calls.append((method, path, actor))
            return self._response(request, 200, {'token': token, 'me': {'id': user_id}})

        authorization = self._header(request, 'Authorization') or ''
        actor = authorization.removeprefix('Bearer synthetic-token-')
        workspace = self._header(request, 'X-Workspace-Id')
        self.calls.append((method, path.split('?', 1)[0], actor))
        if method != 'GET' or actor not in ('initiator', 'b-admin', 'noninitiator'):
            return self._response(request, 500, _error('INTERNAL'))

        if path == '/api/v1/templates?limit=1':
            if actor == 'initiator' and workspace == self.fixture['userWorkspaceId']:
                return self._response(request, 403, _error('FORBIDDEN'))
            if actor == 'b-admin' and workspace == self.fixture['userWorkspaceId']:
                return self._response(request, 200, {'items': [], 'nextCursor': None})
        if path == '/api/v1/templates/' + self.fixture['templateId']:
            if actor in ('initiator', 'noninitiator') and workspace == self.fixture['workspaceId']:
                return self._response(request, 200, {'id': self.fixture['templateId']})
            return self._response(request, 404, _error())
        expected_version_path = (
            '/api/v1/templates/' + self.fixture['templateId'] + '/versions/'
            + self.fixture['templateVersionId']
        )
        if path == expected_version_path:
            if actor in ('initiator', 'noninitiator') and workspace == self.fixture['workspaceId']:
                return self._response(request, 200, {
                    'id': self.fixture['templateVersionId'],
                    'templateId': self.fixture['templateId'],
                })
            return self._response(request, 404, _error())
        if path.startswith('/api/v1/templates/') and '/versions/' in path:
            return self._response(request, 404, _error())
        if path.startswith('/api/v1/templates/'):
            return self._response(request, 404, _error())
        if path.startswith('/api/v1/devices?serial='):
            if actor == 'initiator' and workspace == self.fixture['workspaceId']:
                return self._response(request, 200, {
                    'items': [self.device], 'nextCursor': None,
                })
            return self._response(request, 200, {'items': [], 'nextCursor': None})
        if path.startswith('/api/v1/provisioning-operations/'):
            operation_id = path.rsplit('/', 1)[-1]
            if (actor == 'initiator' and workspace == self.fixture['workspaceId']
                    and operation_id == self.fixture['pollOperationId']):
                return self._response(request, 200, {
                    'kind': 'STATUS',
                    'operation': {
                        'kind': 'CREDENTIAL',
                        'operationId': self.fixture['pollOperationId'],
                        'deviceId': self.fixture['pollDeviceId'],
                        'deliveryMode': 'USB_ONE_TIME',
                        'status': 'PENDING',
                        'deliveryStatus': 'PENDING',
                        'secretAvailable': False,
                        'escrowExpiresAt': 'synthetic timestamp',
                        'claimedAt': None,
                        'errorCode': None,
                        'retryCount': 0,
                    },
                })
            return self._response(request, 404, _error())
        return self._response(request, 404, _error())

    @staticmethod
    def assert_local(url):
        if not url.startswith('http://127.0.0.1:3000/'):
            raise AssertionError('fake transport received non-loopback URL')


def _fixture():
    return {
        'adminEmail': 'actor-a@example.invalid',
        'adminUserId': str(uuid4()),
        'bAdminEmail': 'actor-b@example.invalid',
        'bAdminUserId': str(uuid4()),
        'noninitiatorEmail': 'actor-a-secondary@example.invalid',
        'noninitiatorUserId': str(uuid4()),
        'workspaceId': str(uuid4()),
        'userWorkspaceId': str(uuid4()),
        'templateId': str(uuid4()),
        'templateVersionId': str(uuid4()),
        'pollDeviceId': str(uuid4()),
        'pollDeviceSerial': 'INT0508-POLL-0123456789abcdef',
        'pollOperationId': str(uuid4()),
    }


class DenialHttpTests(unittest.TestCase):
    """Ma trận request và validator response chỉ chạy qua transport giả."""

    def test_documented_denial_matrix_returns_fixed_receipt_without_identifiers(self):
        """Receipt cố định không mang định danh và không gọi route ngoài phạm vi."""
        fixture = _fixture()
        fake = FakeDenialOpener(fixture)
        with patch.object(integrated.urllib.request, 'build_opener', return_value=fake):
            receipt = integrated.verify_denial_http(
                'http://127.0.0.1:3000', 'SyntheticPass1', fixture
            )
        self.assertTrue(integrated.validate_denial_http_receipt(receipt))
        self.assertEqual(receipt['bUserTemplatesStatus'], 403)
        self.assertEqual(receipt['foreignVersionUnknownParity'], True)
        self.assertEqual(receipt['noninitiatorPollUnknownParity'], True)
        self.assertEqual(receipt['initiatorSerialExact'], True)
        self.assertEqual(set(receipt), integrated.DENIAL_HTTP_RECEIPT_FIELDS)
        methods = {call[0] for call in fake.calls}
        self.assertEqual(methods, {'GET', 'POST'})
        self.assertTrue(all(method == 'GET' or path == '/api/v1/auth/login'
                            for method, path, _actor in fake.calls))
        self.assertFalse(any('/claim' in call[1] or '/issue' in call[1]
                             or call[1].endswith('/publish') for call in fake.calls))

    def test_generic_404_rejects_outer_extra_fields_and_nonempty_details(self):
        """404 phải giữ nguyên envelope công khai và details rỗng."""
        foreign = (404, _error(extra={'operation': {'credential': 'hidden'}}))
        unknown = (404, _error())
        with self.assertRaisesRegex(RuntimeError, 'FOREIGN_SHAPE'):
            integrated._assert_denial_matches_unknown(
                foreign, unknown, 'INTEGRATED_LAB_DENIAL_TEST'
            )
        with self.assertRaisesRegex(RuntimeError, 'UNKNOWN_SHAPE'):
            integrated._denial_error_signature(
                404, _error(details={'resource': 'unknown'}), 'DENIAL_UNKNOWN'
            )
        with self.assertRaisesRegex(RuntimeError, 'MALFORMED_SHAPE'):
            integrated._denial_error_signature(404, [], 'MALFORMED')

    def test_recovery_and_poll_reject_extra_fields(self):
        """Recovery và poll từ chối field dư có thể mở rộng projection."""
        with self.assertRaisesRegex(RuntimeError, 'RECOVERY_SHAPE'):
            integrated._validate_denial_recovery(
                200, {'items': [], 'nextCursor': None, 'secret': 'x'}, 0,
                'RECOVERY',
            )
        with self.assertRaisesRegex(RuntimeError, 'RECOVERY_SHAPE'):
            integrated._validate_denial_recovery(200, [], 0, 'RECOVERY')
        fixture = _fixture()
        poll = {
            'kind': 'STATUS',
            'operation': {
                'kind': 'CREDENTIAL',
                'operationId': fixture['pollOperationId'],
                'deviceId': fixture['pollDeviceId'],
                'deliveryMode': 'USB_ONE_TIME',
                'status': 'PENDING',
                'deliveryStatus': 'PENDING',
                'secretAvailable': False,
                'escrowExpiresAt': 'synthetic timestamp',
                'claimedAt': None,
                'errorCode': None,
                'retryCount': 0,
                'credential': 'unexpected',
            },
        }
        with self.assertRaisesRegex(RuntimeError, 'POLL_SHAPE'):
            integrated._validate_denial_pending_poll(200, poll, fixture, 'POLL')

    def test_receipt_rejects_missing_fields_and_nonzero_or_false_assertions(self):
        """Parser receipt từ chối field lạ hoặc assertion chưa đạt."""
        receipt = {
            field: (200 if field.endswith('Status') else
                    'RESOURCE_NOT_FOUND' if field.endswith('Code') else
                    True)
            for field in integrated.DENIAL_HTTP_RECEIPT_FIELDS
        }
        receipt.update({
            'bUserTemplatesStatus': 403,
            'bUserTemplatesCode': 'FORBIDDEN',
            'foreignTemplateStatus': 404,
            'foreignVersionStatus': 404,
            'foreignPollStatus': 404,
            'noninitiatorPollStatus': 404,
            'foreignTemplateCode': 'RESOURCE_NOT_FOUND',
            'foreignVersionCode': 'RESOURCE_NOT_FOUND',
            'foreignPollCode': 'RESOURCE_NOT_FOUND',
            'noninitiatorPollCode': 'RESOURCE_NOT_FOUND',
        })
        self.assertTrue(integrated.validate_denial_http_receipt(receipt))
        with self.assertRaisesRegex(ValueError, 'shape'):
            integrated.validate_denial_http_receipt({**receipt, 'email': 'x'})
        receipt['initiatorSerialExact'] = False
        with self.assertRaisesRegex(ValueError, 'assertion'):
            integrated.validate_denial_http_receipt(receipt)

    def test_runner_rejects_nonfixed_mode_arguments_before_preflight(self):
        """Port và mode sai bị từ chối trước mọi bước tạo fixture hoặc listener."""
        with patch.object(integrated, 'ensure_denial_port_available') as preflight:
            with self.assertRaisesRegex(ValueError, 'port 3000'):
                integrated.run(True, 3001, denial_smoke=True)
            with self.assertRaisesRegex(ValueError, 'mutually exclusive'):
                integrated.run(True, 3000, picker_smoke=True, denial_smoke=True)
        preflight.assert_not_called()

    def test_verifier_rejects_any_nonfixed_origin_before_transport_creation(self):
        """Verifier chỉ chấp nhận đúng origin IPv4 loopback đã phê duyệt."""
        with patch.object(integrated.urllib.request, 'build_opener') as build_opener:
            with self.assertRaisesRegex(ValueError, 'fixed to IPv4 loopback'):
                integrated.verify_denial_http('http://example.invalid:3000', 'SyntheticPass1', _fixture())
        build_opener.assert_not_called()


if __name__ == '__main__':
    unittest.main()
