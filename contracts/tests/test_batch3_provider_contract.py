"""Kiểm fixture và strict wire contract Batch 3, độc lập provider side effects."""

import json
import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


def load(relative_path):
    """Đọc fixture hoặc schema theo đường dẫn cố định trong thư mục contract."""
    return json.loads((ROOT / relative_path).read_text(encoding='utf-8'))


class Batch3ProviderContract(unittest.TestCase):
    """Giữ projection và payload đã được các consumer thống nhất."""

    def test_route_hint_allowlist(self):
        """Mọi hint hợp lệ có đúng bốn string field; forged action/route hoặc version bị loại."""
        schema = load('schemas/push/route-hint.v1.json')
        cases = load('fixtures/push/route-hint.v1.json')
        fields = schema['properties']
        self.assertFalse(schema['additionalProperties'])
        self.assertEqual(set(schema['required']), set(fields))

        def accepts(data):
            """Đối chiếu chính bốn constraint wire mà fixture cần bao phủ."""
            return (set(data) == set(fields)
                    and data['schemaVersion'] == fields['schemaVersion']['const']
                    and data['routeType'] in fields['routeType']['enum']
                    and all(isinstance(data[key], str) and re.fullmatch(fields[key]['pattern'], data[key])
                            for key in ('workspaceId', 'notificationId')))

        self.assertTrue(all(accepts(row['data']) for row in cases['valid']))
        self.assertFalse(any(accepts(row['data']) for row in cases['invalid']))

    def test_notification_variant_and_installation_response(self):
        """PUSH_TEST không event, proof chỉ ra khỏi server đúng một lần trên response 201."""
        schemas = load('openapi/android-push.v1.json')['components']['schemas']
        existing = schemas['PushInstallation']
        created = schemas['NewPushInstallation']
        self.assertEqual(set(created['required']) - set(existing['required']), {'installationProof'})
        self.assertNotIn('token', created['properties'])
        self.assertNotIn('token', existing['properties'])
        event, test = (entry['properties'] for entry in load('schemas/push/notification.v1.json')['oneOf'])
        self.assertEqual(event['kind']['const'], 'EVENT')
        self.assertEqual(event['eventId']['type'], 'string')
        self.assertEqual(test['kind']['const'], 'PUSH_TEST')
        self.assertEqual(test['eventId']['type'], 'null')
        self.assertEqual(test['target']['properties']['type']['const'], 'NOTIFICATION')

    def test_separation_of_scoped_projections(self):
        """Delivery Admin không thể nhận private inbox IDs hoặc secret; ACK/resolve vẫn gate rõ."""
        schemas = load('openapi/batch3-workspace-reads.v1.json')['components']['schemas']
        diagnostic = schemas['PushDelivery']
        fields = set(diagnostic['properties'])
        self.assertFalse(diagnostic['additionalProperties'])
        self.assertTrue(fields.isdisjoint({
            'recipientId', 'notificationId', 'installationId', 'token', 'tokenHash', 'installationProof',
            'sessionId', 'providerMessageId', 'rawError', 'readAt', 'acknowledgedAt',
        }))
        self.assertEqual(diagnostic['properties']['attempts']['maxItems'], 4)
        event = load('openapi/event-mutations.v1.json')
        self.assertEqual(event['info']['x-contract-status'], 'BLOCKED_DEPENDENCY')
