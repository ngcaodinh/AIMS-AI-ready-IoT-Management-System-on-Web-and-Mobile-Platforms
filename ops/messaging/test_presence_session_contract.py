"""Fixture admission. Toàn bộ metadata phiên trong file này là dữ liệu tổng hợp."""

from dataclasses import dataclass
import unittest


@dataclass(frozen=True)
class BrokerSessionFixture:
    device: str
    connection: str
    credential_generation: int


# Kiểm tra provenance từ adapter giả lập. Payload luôn ở ngoài phép so sánh này.
def admits_current_session(current, transport_session):
    return current is not None and current == transport_session


class PresenceSessionContractTest(unittest.TestCase):
    # Giữ cùng boot trên hai hello. Chỉ metadata kết nối hiện hành cho phép admission.
    def test_reconnect_rejects_delayed_hello_from_previous_connection(self):
        original = BrokerSessionFixture("a", "connection-1", 1)
        reconnected = BrokerSessionFixture("a", "connection-2", 1)
        previous_hello = (original, {"bootId": "same-boot", "seq": 1})
        current_hello = (reconnected, {"bootId": "same-boot", "seq": 2})

        self.assertTrue(admits_current_session(original, previous_hello[0]))
        self.assertFalse(admits_current_session(reconnected, previous_hello[0]))
        self.assertTrue(admits_current_session(reconnected, current_hello[0]))

    # Đóng admission lúc rotate chưa đối soát. Sau đó chỉ nhận phiên của generation mới.
    def test_rotation_rejects_in_flight_old_generation(self):
        original = BrokerSessionFixture("a", "connection-1", 1)
        rotated = BrokerSessionFixture("a", "connection-2", 2)

        self.assertFalse(admits_current_session(None, original))
        self.assertFalse(admits_current_session(rotated, original))
        self.assertTrue(admits_current_session(rotated, rotated))

    # Sau revoke, kết quả thiếu phiên hoặc hello đến muộn không được khôi phục admission.
    def test_revocation_has_no_current_session(self):
        revoked = BrokerSessionFixture("a", "connection-1", 1)

        self.assertFalse(admits_current_session(None, revoked))
        self.assertFalse(admits_current_session(None, None))

    # Payload tự khai trùng metadata hiện hành vẫn thiếu thẩm quyền khi adapter chưa xác nhận.
    def test_payload_claim_is_not_transport_provenance(self):
        current = BrokerSessionFixture("a", "connection-1", 1)
        other_device = BrokerSessionFixture("b", "connection-1", 1)
        claimed_hello = {"data": {"device": "a", "connection": "connection-1",
                                  "credential_generation": 1}, "transport_session": None}

        self.assertEqual(BrokerSessionFixture(**claimed_hello["data"]), current)
        self.assertFalse(admits_current_session(current, claimed_hello["transport_session"]))
        self.assertFalse(admits_current_session(current, other_device))
        self.assertTrue(admits_current_session(other_device, other_device))
