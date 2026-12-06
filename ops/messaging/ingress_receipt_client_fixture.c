/* Thiết bị tổng hợp cho một phiên TLS MQTT 3.1.1 trong broker fixture. */
#define _POSIX_C_SOURCE 200809L
#include <mosquitto/libmosquitto.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct fixture {
    char receipts[96], hello[96], telemetry[96], results[96];
    char hello_payload[4097], telemetry_payload[4097];
    int sent, received, failed, command_mode, result_mode, result_packet;
};

/* Param: buffer, size — đọc đúng một dòng fixture giới hạn và gỡ newline. */
static int line(char *buffer, size_t size)
{
    if (!fgets(buffer, (int)size, stdin)) return 0;
    size_t length = strlen(buffer);
    if (!length || buffer[length-1] != '\n') return 0;
    buffer[length-1] = '\0';
    return 1;
}

/* Param: mqtt, context, code — chỉ subscribe chính topic receipt sau CONNECT đã thành công. */
static void connected(struct mosquitto *mqtt, void *context, int code)
{
    struct fixture *f = context;
    if (code || mosquitto_subscribe(mqtt, NULL, f->receipts, 1) != MOSQ_ERR_SUCCESS) f->failed = 1;
}

/* Param: mqtt, context, packet, count, granted — gửi hai gói theo thứ tự sau SUBACK. */
static void subscribed(struct mosquitto *mqtt, void *context, int packet, int count, const int *granted)
{
    struct fixture *f = context;
    (void)packet;
    if (count != 1 || granted[0] != 1
        || mosquitto_publish(mqtt, NULL, f->hello, (int)strlen(f->hello_payload), f->hello_payload, 1, false)
        || (mosquitto_publish(mqtt, NULL, f->telemetry,
            (int)strlen(f->telemetry_payload), f->telemetry_payload, 1, false)))
        f->failed = 1;
}

/* Param: mqtt, context, packet — chỉ đánh dấu khi cả HELLO lẫn telemetry đã có PUBACK. */
static void published(struct mosquitto *mqtt, void *context, int packet)
{
    struct fixture *f = context;
    (void)mqtt;
    (void)packet;
    if (++f->sent == 2 && !f->result_mode) {
        puts("FIXTURE_TELEMETRY_PUBACK");
        fflush(stdout);
    }
    if (f->result_mode && f->result_packet == packet) {
        // CLOSE sẽ fence binding ngay; giữ kết nối đến khi consumer commit result hiện tại.
        char settled[16];
        puts("FIXTURE_RESULT_PUBACK");
        fflush(stdout);
        if (line(settled, sizeof(settled)) && !strcmp(settled, "SETTLED")) f->received = 1;
        else f->failed = 1;
    }
}

/* Param: mqtt, context, event — xác nhận topic, QoS và retain, chỉ in payload synthetic. */
static void delivered(struct mosquitto *mqtt, void *context, const struct mosquitto_message *event)
{
    struct fixture *f = context;
    (void)mqtt;
    if (strcmp(event->topic, f->receipts) || event->qos != 1 || event->retain
        || event->payloadlen <= 0 || event->payloadlen > (f->command_mode ? 4096 : 96)) {
        f->failed = 1;
        return;
    }
    printf("%s %.*s\n", f->command_mode ? "FIXTURE_COMMAND" : "FIXTURE_STORED",
        event->payloadlen, (const char *)event->payload);
    fflush(stdout);
    if (!f->result_mode) {
        f->received = 1;
        return;
    }
    // Owner fixture đối chiếu Command trước khi gửi kết quả synthetic qua cùng kết nối.
    char result[4097];
    if (f->result_packet || !line(result, sizeof(result))
        || mosquitto_publish(mqtt, &f->result_packet, f->results, (int)strlen(result),
            result, 1, false)) f->failed = 1;
}

/* Input: username, clientId, Device; mật khẩu/HELLO/telemetry chỉ vào stdin. */
int main(int argc, char **argv)
{
    if ((argc != 4 && (argc != 5 || (strcmp(argv[4], "--commands")
        && strcmp(argv[4], "--command-result")))) || strlen(argv[3]) != 36) return 2;
    signal(SIGPIPE, SIG_IGN);
    struct fixture f = {0};
    f.command_mode = argc == 5;
    f.result_mode = f.command_mode && !strcmp(argv[4], "--command-result");
    char password[128];
    if (!line(password, sizeof(password)) || !line(f.hello_payload, sizeof(f.hello_payload))
        || !line(f.telemetry_payload, sizeof(f.telemetry_payload))) return 2;
    snprintf(f.receipts, sizeof(f.receipts), "iot/v1/devices/%s/%s", argv[3],
        f.command_mode ? "commands" : "receipts");
    snprintf(f.hello, sizeof(f.hello), "iot/v1/devices/%s/hello", argv[3]);
    snprintf(f.telemetry, sizeof(f.telemetry), "iot/v1/devices/%s/%s", argv[3],
        f.result_mode ? "heartbeat" : "telemetry");
    snprintf(f.results, sizeof(f.results), "iot/v1/devices/%s/results", argv[3]);
    if (mosquitto_lib_init()) return 2;
    struct mosquitto *mqtt = mosquitto_new(argv[2], true, &f);
    int proto = MQTT_PROTOCOL_V311;
    if (!mqtt || mosquitto_int_option(mqtt, MOSQ_OPT_PROTOCOL_VERSION, proto)
        || mosquitto_username_pw_set(mqtt, argv[1], password)
        || mosquitto_tls_set(mqtt, "/fixture-tls/ca.crt", NULL, NULL, NULL, NULL)) return 2;
    memset(password, 0, sizeof(password));
    mosquitto_connect_callback_set(mqtt, connected);
    mosquitto_subscribe_callback_set(mqtt, subscribed);
    mosquitto_publish_callback_set(mqtt, published);
    mosquitto_message_callback_set(mqtt, delivered);
    if (mosquitto_connect(mqtt, "localhost", 18883, 5)) return 2;
    time_t start = time(NULL);
    while (time(NULL) - start < 12 && !f.failed && !f.received)
        if (mosquitto_loop(mqtt, 100, 1) != MOSQ_ERR_SUCCESS) break;
    int verdict = f.received && !f.failed ? 0 : 3;
    mosquitto_disconnect(mqtt);
    mosquitto_loop(mqtt, 50, 1);
    mosquitto_destroy(mqtt);
    mosquitto_lib_cleanup();
    return verdict;
}
