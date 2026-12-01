/* Plugin PoC cho đúng hai identity giả, dùng callback công khai của Mosquitto 2.1.4. */
#include <inttypes.h>
#include <string.h>
#include <mosquitto/broker.h>

struct session_binding {
    const char *identity;
    const char *hello_topic;
    const struct mosquitto *client;
    uint64_t epoch;
};

static struct session_binding bindings[] = {
    {"presence-a", "presence-lab/presence-a/hello", NULL, 0},
    {"presence-b", "presence-lab/presence-b/hello", NULL, 0},
};
static uint64_t last_epoch;
static mosquitto_plugin_id_t *plugin_id;

/* Đối chiếu danh tính từ broker đã xác thực với client ID đã được DynSec ràng buộc. */
static int record_connect(struct mosquitto *client)
{
    const char *username = mosquitto_client_username(client);
    const char *client_id = mosquitto_client_id(client);
    if (!username || !client_id || strcmp(username, client_id) != 0) {
        return MOSQ_ERR_SUCCESS;
    }

    for (size_t index = 0; index < sizeof(bindings) / sizeof(bindings[0]); index++) {
        struct session_binding *binding = &bindings[index];
        if (strcmp(username, binding->identity) == 0) {
            /* Epoch chỉ so sánh trong vòng đời broker lab, không quay vòng về 0. */
            if (last_epoch == UINT64_MAX) {
                binding->client = NULL;
                return MOSQ_ERR_UNKNOWN;
            }
            binding->client = client;
            binding->epoch = ++last_epoch;
            mosquitto_log_printf(MOSQ_LOG_NOTICE, "presence-provenance connect %s %" PRIu64 " 0",
                                 binding->identity, binding->epoch);
            break;
        }
    }
    return MOSQ_ERR_SUCCESS;
}

/* Chỉ snapshot marker giả có định dạng cố định; tuyệt đối không in payload tùy ý. */
static int record_ingress(const struct mosquitto_evt_message *message)
{
    static const char prefix[] = "{\"bootId\":\"synthetic-boot\",\"seq\":";
    const size_t marker_offset = sizeof(prefix) - 1;
    for (size_t index = 0; index < sizeof(bindings) / sizeof(bindings[0]); index++) {
        const struct session_binding *binding = &bindings[index];
        if (strcmp(message->topic, binding->hello_topic) != 0) {
            continue;
        }

        /* So khớp đúng context ở CONNECT, không nhận session qua topic hoặc JSON. */
        const char *payload = message->payload;
        if (!message->client || message->client != binding->client || message->qos != 1
                || message->retain || !payload || message->payloadlen != marker_offset + 2
                || memcmp(payload, prefix, marker_offset) != 0
                || payload[marker_offset] < '1' || payload[marker_offset] > '9'
                || payload[marker_offset + 1] != '}') {
            return MOSQ_ERR_ACL_DENIED;
        }
        mosquitto_log_printf(MOSQ_LOG_NOTICE, "presence-provenance ingress %s %" PRIu64 " %c",
                             binding->identity, binding->epoch, payload[marker_offset]);
        break;
    }
    return MOSQ_ERR_SUCCESS;
}

/* Xóa đúng context bị ngắt; DISCONNECT cũ không được xóa binding của phiên thay thế. */
static void record_disconnect(const struct mosquitto *client)
{
    for (size_t index = 0; index < sizeof(bindings) / sizeof(bindings[0]); index++) {
        struct session_binding *binding = &bindings[index];
        if (client && binding->client == client) {
            binding->client = NULL;
            mosquitto_log_printf(MOSQ_LOG_NOTICE, "presence-provenance disconnect %s %" PRIu64 " 0",
                                 binding->identity, binding->epoch);
            break;
        }
    }
}

/* Chuyển ba loại sự kiện broker thành bản ghi tuần tự, gồm ingress bị từ chối nếu thiếu binding. */
static int observe(int event, void *event_data, void *userdata)
{
    (void)userdata;
    switch (event) {
        case MOSQ_EVT_CONNECT:
            return record_connect(((struct mosquitto_evt_connect *)event_data)->client);
        case MOSQ_EVT_MESSAGE_IN:
            return record_ingress(event_data);
        case MOSQ_EVT_DISCONNECT:
            record_disconnect(((struct mosquitto_evt_disconnect *)event_data)->client);
            return MOSQ_ERR_SUCCESS;
    }
    return MOSQ_ERR_INVAL;
}

static const int events[] = {MOSQ_EVT_CONNECT, MOSQ_EVT_MESSAGE_IN, MOSQ_EVT_DISCONNECT};

/* Chọn ABI plugin v5 khi broker cung cấp, để từ chối ABI ngoài phạm vi PoC. */
int mosquitto_plugin_version(int count, const int *versions)
{
    for (int index = 0; index < count; index++) {
        if (versions[index] == 5) {
            return 5;
        }
    }
    return -1;
}

/* Đăng ký cả ba callback; gỡ mọi đăng ký trước đó nếu khởi tạo thất bại. */
int mosquitto_plugin_init(mosquitto_plugin_id_t *identifier, void **userdata,
                          struct mosquitto_opt *options, int option_count)
{
    (void)userdata;
    (void)options;
    (void)option_count;
    plugin_id = identifier;
    for (size_t index = 0; index < sizeof(events) / sizeof(events[0]); index++) {
        int result = mosquitto_callback_register(identifier, events[index], observe, NULL, NULL);
        if (result != MOSQ_ERR_SUCCESS) {
            for (size_t registered = 0; registered < index; registered++) {
                mosquitto_callback_unregister(identifier, events[registered], observe, NULL);
            }
            return result;
        }
    }
    return MOSQ_ERR_SUCCESS;
}

/* Gỡ callback khi broker tắt; mọi binding và epoch thuộc riêng process broker lab. */
int mosquitto_plugin_cleanup(void *userdata, struct mosquitto_opt *options, int option_count)
{
    (void)userdata;
    (void)options;
    (void)option_count;
    for (size_t index = 0; index < sizeof(events) / sizeof(events[0]); index++) {
        mosquitto_callback_unregister(plugin_id, events[index], observe, NULL);
    }
    return MOSQ_ERR_SUCCESS;
}
