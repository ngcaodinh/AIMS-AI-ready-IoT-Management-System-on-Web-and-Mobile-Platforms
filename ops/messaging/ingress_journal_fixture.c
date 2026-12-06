/* Adapter v1 cho fixture một binding đã readback; không cấp quyền hoặc chạy ở listener sản phẩm. */
#define _POSIX_C_SOURCE 200809L
#include <fcntl.h>
#include <inttypes.h>
#include <libpq-fe.h>
#include <mosquitto/broker.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

struct stored_receipt {
    char sequence[21], connection[37], credential[37], boot[37], message[37];
    char payload[96];
};

struct command_delivery {
    char attempt[37], connection[37], payload[4097];
};

struct fixture {
    const char *slot, *term, *incarnation, *workspace, *device, *principal, *alias, *generation;
    PGconn *control, *producer, *publisher, *command_publisher;
    const struct mosquitto *client;
    mosquitto_plugin_id_t *plugin;
    char connection[37], attempt[37], body[8192];
    char receipt_topic[80];
    struct stored_receipt receipt;
    char command_topic[80];
    struct command_delivery command;
    uint64_t revision;
    int closed;
};

/* Tạo UUID v4 từ entropy Linux; không tái sử dụng ID để mở phiên thay thế. */
static int uuid4(char id[37])
{
    unsigned char bytes[16];
    FILE *random = fopen("/dev/urandom", "rb");
    if (!random) return 0;
    size_t n = fread(bytes, 1, sizeof(bytes), random);
    fclose(random);
    if (n != sizeof(bytes)) return 0;
    bytes[6] = (bytes[6] & 15U) | 64U;
    bytes[8] = (bytes[8] & 63U) | 128U;
    return snprintf(id, 37, "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
        bytes[0],bytes[1],bytes[2],bytes[3],bytes[4],bytes[5],bytes[6],bytes[7],
        bytes[8],bytes[9],bytes[10],bytes[11],bytes[12],bytes[13],bytes[14],bytes[15]) == 36;
}

/* Param: text, shape — kiểm metadata fixture trước khi ghép chuỗi JSON đã giới hạn. */
static int token(const char *text, const char *shape)
{
    return text && *text && strlen(text) == strspn(text, shape);
}

/* Param: f, receipt — recheck lineage qua login publisher; không đọc row thô hoặc đổi authority. */
static int can_deliver(struct fixture *f, const struct stored_receipt *receipt)
{
    if (f->closed || !f->publisher || !f->client || strcmp(f->connection, receipt->connection)
        || strcmp(f->principal, receipt->credential)) return 0;
    const char *args[] = {f->slot, f->term, f->incarnation, receipt->sequence,
        receipt->connection, receipt->credential, receipt->boot, receipt->message};
    PGresult *result = PQexecParams(f->publisher,
        "SELECT ingress_delivery_fixture.can_deliver_stored("
        "$1,$2::bigint,$3::uuid,$4::bigint,$5::uuid,$6::uuid,$7::uuid,$8::uuid)",
        8, NULL, args, NULL, NULL, 0);
    int permitted = result && PQresultStatus(result) == PGRES_TUPLES_OK
        && PQntuples(result) == 1 && !PQgetisnull(result, 0, 0)
        && strcmp(PQgetvalue(result, 0, 0), "t") == 0;
    PQclear(result);
    return permitted;
}

/* Param: input — chỉ đọc một frame metadata giới hạn; JSON MQTT do broker tạo riêng. */
static int read_receipt(struct stored_receipt *receipt)
{
    static const char path[] = "/run/ingress/stored-receipt";
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW);
    if (fd < 0) return 0;
    unlink(path);
    char input[192];
    ssize_t size = read(fd, input, sizeof(input));
    close(fd);
    if (size <= 0 || (size_t)size >= sizeof(input)) return 0;
    input[size] = '\0';
    char extra;
    if (sscanf(input, "%20[0-9] %36[0-9a-f-] %36[0-9a-f-] %36[0-9a-f-] %36[0-9a-f-] %c",
        receipt->sequence,receipt->connection,receipt->credential,receipt->boot,receipt->message,
        &extra) != 5 || strlen(receipt->connection) != 36 || strlen(receipt->credential) != 36
        || strlen(receipt->boot) != 36 || strlen(receipt->message) != 36) return 0;
    snprintf(receipt->payload, sizeof(receipt->payload),
        "{\"status\":\"STORED\",\"messageId\":\"%s\"}", receipt->message);
    return 1;
}

/* Param: f — tmpfs mode 0700 do fixture sở hữu; thiết bị MQTT không có đường tới handoff. */
static void publish_stored(struct fixture *f)
{
    if (!f->publisher || f->closed || !f->client || f->receipt.payload[0]) return;
    struct stored_receipt candidate = {0};
    if (!read_receipt(&candidate)) return;
    /* Client ID chỉ chọn queue. MESSAGE_OUT mới quyết định tại đúng socket và UUID. */
    f->receipt = candidate;
    if (mosquitto_broker_publish_copy(f->alias, f->receipt_topic, (int)strlen(candidate.payload),
            candidate.payload, 1, false, NULL) != MOSQ_ERR_SUCCESS)
        f->receipt.payload[0] = '\0';
}

/* Param: f, m — đối chiếu socket đích, UUID và PostgreSQL ngay trước khi phát packet. */
static int deliver_stored(struct fixture *f, const struct mosquitto_evt_message *m)
{
    if (!f->publisher || !m->topic || strcmp(m->topic, f->receipt_topic)) return MOSQ_ERR_SUCCESS;
    int matches = f->receipt.payload[0] && m->payload && m->client == f->client
        && m->qos == 1 && !m->retain && m->payloadlen == strlen(f->receipt.payload)
        && memcmp(m->payload, f->receipt.payload, m->payloadlen) == 0;
    int permit = matches && can_deliver(f, &f->receipt);
    if (matches) f->receipt.payload[0] = '\0';
    if (permit) return MOSQ_ERR_SUCCESS;
    mosquitto_log_printf(MOSQ_LOG_NOTICE, "fixture STORED outgoing binding denied");
    return MOSQ_ERR_ACL_DENIED;
}

/* The owner handoff contains only an attempt UUID. The broker loads the payload from its scoped
 * database routine, which consumes the grant before queuing a packet. */
static void publish_command(struct fixture *f)
{
    if (!f->command_publisher || f->closed || !f->client || f->command.payload[0]) return;
    const char *path = "/run/ingress/command-attempt";
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW);
    if (fd < 0) return;
    unlink(path);
    char attempt[39] = {0};
    ssize_t length = read(fd, attempt, sizeof(attempt) - 1);
    close(fd);
    if ((length != 36 && (length != 37 || attempt[36] != '\n')) ||
        strspn(attempt, "0123456789abcdef-") != 36) return;
    attempt[36] = '\0';
    const char *args[] = {attempt, f->connection};
    PGresult *row = PQexecParams(f->command_publisher,
        "SELECT command_lab.take_egress($1::uuid,$2::uuid)", 2, NULL, args, NULL, NULL, 0);
    if (!row || PQresultStatus(row) != PGRES_TUPLES_OK || PQntuples(row) != 1 ||
        PQgetisnull(row, 0, 0) || PQgetlength(row, 0, 0) <= 0 ||
        PQgetlength(row, 0, 0) >= (int)sizeof(f->command.payload)) {
        PQclear(row);
        return;
    }
    memcpy(f->command.attempt, attempt, sizeof(f->command.attempt));
    memcpy(f->command.connection, f->connection, sizeof(f->command.connection));
    size_t payload_size = (size_t)PQgetlength(row, 0, 0);
    memcpy(f->command.payload, PQgetvalue(row, 0, 0), payload_size);
    f->command.payload[payload_size] = '\0';
    PQclear(row);
    if (mosquitto_broker_publish_copy(f->alias, f->command_topic, (int)payload_size,
            f->command.payload, 1, false, NULL) != MOSQ_ERR_SUCCESS)
        f->command.payload[0] = '\0';
}

/* Client ID selects the queue, never the delivery authority. */
static int deliver_command(struct fixture *f, const struct mosquitto_evt_message *m)
{
    if (!f->command_publisher || !m->topic || strcmp(m->topic, f->command_topic)) return MOSQ_ERR_SUCCESS;
    int matches = f->command.payload[0] && m->payload && m->qos == 1 && !m->retain &&
        m->payloadlen == strlen(f->command.payload) && memcmp(m->payload, f->command.payload, m->payloadlen) == 0;
    if (!matches) return MOSQ_ERR_ACL_DENIED;
    f->command.payload[0] = '\0';
    if (f->closed || m->client != f->client || strcmp(f->connection, f->command.connection))
        return MOSQ_ERR_ACL_DENIED;
    const char *args[] = {f->command.attempt, f->connection};
    PGresult *row = PQexecParams(f->command_publisher,
        "SELECT command_lab.egress_current($1::uuid,$2::uuid)", 2, NULL, args, NULL, NULL, 0);
    int permit = row && PQresultStatus(row) == PGRES_TUPLES_OK && PQntuples(row) == 1 &&
        !PQgetisnull(row, 0, 0) && strcmp(PQgetvalue(row, 0, 0), "t") == 0;
    PQclear(row);
    return permit ? MOSQ_ERR_SUCCESS : MOSQ_ERR_ACL_DENIED;
}

/* Output: DB monotonic budget dùng cho một lần đợi COMMIT; không đi vào receivedAt. */
static int64_t monotonic_ms(void)
{
    struct timespec value;
    if (clock_gettime(CLOCK_MONOTONIC, &value)) return -1;
    return (int64_t)value.tv_sec * 1000 + value.tv_nsec / 1000000;
}

/* Param: db, events, deadline — chờ đúng socket libpq trong ngân sách tuyệt đối của callback. */
static int wait_commit_socket(PGconn *db, short events, int64_t deadline)
{
    int64_t now = monotonic_ms();
    struct pollfd socket = { .fd = PQsocket(db), .events = events, .revents = 0 };
    return socket.fd >= 0 && now >= 0 && deadline > now
        && poll(&socket, 1, (int)(deadline - now)) == 1
        && (socket.revents & events) && !(socket.revents & (POLLERR | POLLNVAL));
}

/* Param: db, deadline — đọc một kết quả COMMIT mà không đợi vô hạn khi peer im lặng. */
static int wait_commit_result(PGconn *db, int64_t deadline)
{
    while (PQisBusy(db))
        if (!wait_commit_socket(db, POLLIN, deadline) || !PQconsumeInput(db)) return 0;
    return 1;
}

/* Param: db — chỉ chấp nhận COMMIT nếu nhận đủ command tag và kết thúc response. */
static int confirmed_commit(PGconn *db)
{
    int64_t started = monotonic_ms();
    if (started < 0 || PQsetnonblocking(db, 1) || !PQsendQuery(db, "COMMIT")) return 0;
    /* Fault fixture cần cửa sổ quan sát, không đổi ngân sách của đường smoke thường. */
    int64_t deadline = started + (getenv("AIMS_FIXTURE_LOSE_COMMIT") ? 4000 : 1500);
    int flush;
    while ((flush = PQflush(db)) == 1)
        if (!wait_commit_socket(db, POLLOUT, deadline)) return 0;
    if (flush || !wait_commit_result(db, deadline)) return 0;
    PGresult *result = PQgetResult(db);
    int committed = result && PQresultStatus(result) == PGRES_COMMAND_OK
        && strcmp(PQcmdStatus(result), "COMMIT") == 0;
    PQclear(result);
    if (!committed || !wait_commit_result(db, deadline)) return 0;
    result = PQgetResult(db);
    if (result) {
        PQclear(result);
        return 0;
    }
    return PQsetnonblocking(db, 0) == 0;
}

/* Param: channel, query, argc, args — chỉ routine và COMMIT đã xác nhận mới cho callback thành công. */
static int commit_call(PGconn **channel, const char *query, int argc, const char *const *args)
{
    PGconn *db = *channel;
    if (!db || PQstatus(db) != CONNECTION_OK) return 0;
    PGresult *result = PQexec(db, getenv("AIMS_FIXTURE_LOSE_COMMIT")
        ? "BEGIN; SET LOCAL synchronous_commit=on; SET LOCAL statement_timeout='3500ms';"
        : "BEGIN; SET LOCAL synchronous_commit=on; SET LOCAL statement_timeout='1200ms';");
    int begun = result && PQresultStatus(result) == PGRES_COMMAND_OK;
    PQclear(result);
    if (!begun) return 0;
    result = PQexecParams(db, query, argc, NULL, args, NULL, NULL, 0);
    int appended = result && PQresultStatus(result) == PGRES_TUPLES_OK
        && PQntuples(result) == 1 && PQnfields(result) == 1 && !PQgetisnull(result, 0, 0);
    PQclear(result);
    if (!appended) {
        PQclear(PQexec(db, "ROLLBACK"));
        return 0;
    }
    if (confirmed_commit(db)) return 1;
    /* Kết quả chưa rõ không được dùng lại connection hoặc tự chạy attempt khác. */
    PQfinish(db);
    *channel = NULL;
    return 0;
}

/* Param: f, kind — chỉ control login của slot được so lại binding issuer và ghi OPEN/CLOSE. */
static int lifecycle(struct fixture *f, const char *kind)
{
    char attempt[37], revision[21];
    if (f->revision == INT64_MAX || !uuid4(attempt)) return 0;
    snprintf(revision, sizeof(revision), "%" PRIu64, ++f->revision);
    const char *args[] = {f->slot,f->term,f->incarnation,attempt,kind,revision,
        f->workspace,f->device,f->principal,f->generation,f->alias,f->connection};
    return commit_call(&f->control,
        "SELECT public.append_ingress_lifecycle_v1($1,$2::bigint,$3::uuid,$4::uuid,$5,$6::bigint,"
        "pg_catalog.jsonb_build_object('workspaceId',$7::text,'deviceId',$8::text,"
        "'credentialId',$9::text,'principal',$9::text,'credentialGeneration',$10::text,"
        "'clientId',$11::text,'connectionId',$12::text))", 12, args);
}

/* Param: input, size, output — mã hóa tối đa 4096 byte vào buffer fixture 5465 byte. */
static void encode64(const unsigned char *input, size_t size, char *output)
{
    static const char alphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for (size_t i = 0; i < size; i += 3) {
        unsigned v = (unsigned)input[i] << 16;
        if (i + 1 < size) v |= (unsigned)input[i + 1] << 8;
        if (i + 2 < size) v |= input[i + 2];
        *output++ = alphabet[v >> 18];
        *output++ = alphabet[(v >> 12) & 63U];
        *output++ = i + 1 < size ? alphabet[(v >> 6) & 63U] : '=';
        *output++ = i + 2 < size ? alphabet[v & 63U] : '=';
    }
    *output = '\0';
}

/* Param: f, m — đóng băng đúng callback, lấy thời gian broker và giữ nguyên bytes nếu mất COMMIT. */
static int save_attempt(struct fixture *f, const struct mosquitto_evt_message *m)
{
    char payload[5465], timestamp[32], seconds[21];
    struct timespec now;
    struct tm utc;
    if (!m->payload || m->payloadlen == 0 || m->payloadlen > 4096 ||
        !uuid4(f->attempt) || clock_gettime(CLOCK_REALTIME, &now) ||
        !gmtime_r(&now.tv_sec, &utc) ||
        strftime(seconds, sizeof(seconds), "%Y-%m-%dT%H:%M:%S", &utc) != 19) return 0;
    if (snprintf(timestamp, sizeof(timestamp), "%s.%06ldZ", seconds, now.tv_nsec / 1000L) != 27) return 0;
    encode64(m->payload, m->payloadlen, payload);
    int n = snprintf(f->body, sizeof(f->body),
        "{\"schemaVersion\":1,\"type\":\"INGRESS\",\"appendId\":\"%s\",\"binding\":{"
        "\"workspaceId\":\"%s\",\"deviceId\":\"%s\",\"credentialId\":\"%s\","
        "\"principal\":\"%s\",\"credentialGeneration\":\"%s\",\"clientId\":\"%s\","
        "\"connectionId\":\"%s\"},\"topic\":\"%s\",\"qos\":1,\"retain\":false,"
        "\"receivedAt\":\"%s\",\"payloadBase64\":\"%s\"}",
        f->attempt,f->workspace,f->device,f->principal,f->principal,f->generation,f->alias,
        f->connection,m->topic,timestamp,payload);
    return n > 0 && (size_t)n < sizeof(f->body);
}

/* Param: event, data, userdata — OPEN chưa commit thì không có context dùng được cho PUBLISH. */
static int callback(int event, void *data, void *userdata)
{
    struct fixture *f = userdata;
    if (event == MOSQ_EVT_TICK) {
        publish_stored(f);
        publish_command(f);
        return MOSQ_ERR_SUCCESS;
    }
    if (event == MOSQ_EVT_MESSAGE_OUT) {
        int receipt = deliver_stored(f, data);
        return receipt == MOSQ_ERR_SUCCESS ? deliver_command(f, data) : receipt;
    }
    if (event == MOSQ_EVT_CONNECT) {
        struct mosquitto *client = ((struct mosquitto_evt_connect *)data)->client;
        const char *principal = mosquitto_client_username(client);
        const char *alias = mosquitto_client_id(client);
        if (!principal || strcmp(principal, f->principal)) return MOSQ_ERR_SUCCESS;
        if (f->closed || f->client || !alias || strcmp(alias, f->alias) ||
            !uuid4(f->connection) || !lifecycle(f, "OPEN")) {
            f->closed = 1;
            /* CONNACK có thể đã phát; Mosquitto không dùng return CONNECT để từ chối. */
            if (alias) mosquitto_kick_client_by_clientid(alias, false);
            else mosquitto_kick_client_by_username(principal, false);
            return MOSQ_ERR_UNKNOWN;
        }
        f->client = client;
        return MOSQ_ERR_SUCCESS;
    }
    if (event == MOSQ_EVT_DISCONNECT) {
        if (((struct mosquitto_evt_disconnect *)data)->client == f->client && f->client) {
            f->client = NULL;
            if (!lifecycle(f, "CLOSE")) f->closed = 1;
        }
        return MOSQ_ERR_SUCCESS;
    }
    const struct mosquitto_evt_message *m = data;
    static const char root[] = "iot/v1/devices/";
    if (!m->topic || strncmp(m->topic, root, sizeof(root) - 1)) return MOSQ_ERR_SUCCESS;
    const char *tail = m->topic + sizeof(root) - 1;
    if (f->closed || !f->client || m->client != f->client || m->qos != 1 || m->retain ||
        strlen(tail) < 38 || strncmp(tail, f->device, 36) || tail[36] != '/')
        return MOSQ_ERR_UNKNOWN;
    const char *leaf = tail + 37;
    /* Chỉ fixture Command ghi results; vẫn bắt buộc cùng kết nối và commit journal trước PUBACK. */
    if (strcmp(leaf, "hello") && strcmp(leaf, "heartbeat") && strcmp(leaf, "telemetry") &&
        (!f->command_publisher || strcmp(leaf, "results")))
        return MOSQ_ERR_UNKNOWN;
    const char *args[] = {f->slot, f->term, f->incarnation, f->body};
    if (!save_attempt(f, m) || !commit_call(&f->producer,
        "SELECT public.append_ingress_v1($1,$2::bigint,$3::uuid,pg_catalog.convert_to($4,'UTF8'))",
        4, args)) {
        /* Chặn retry trong process sau kết quả bất định; không phát PUBACK hay STORED. */
        f->closed = 1;
        return MOSQ_ERR_UNKNOWN;
    }
    f->body[0] = '\0';
    return MOSQ_ERR_SUCCESS;
}

/* Param: login — service name cố định của fixture, yêu cầu hostname và client cert qua libpq. */
static PGconn *connect_cert(const char *login)
{
    const char *keys[] = {"service", "sslmode", "connect_timeout", NULL};
    const char *values[] = {login, "verify-full", "2", NULL};
    PGconn *db = PQconnectdbParams(keys, values, 0);
    if (db && PQstatus(db) == CONNECTION_OK && PQsslInUse(db)) return db;
    if (db) PQfinish(db);
    return NULL;
}

static const int events[] = { MOSQ_EVT_CONNECT, MOSQ_EVT_MESSAGE_IN, MOSQ_EVT_DISCONNECT,
    MOSQ_EVT_TICK, MOSQ_EVT_MESSAGE_OUT };

/* Param: count, versions — chọn ABI broker v5 đã ghim; từ chối mọi ABI khác. */
int mosquitto_plugin_version(int count, const int *versions)
{
    for (int i = 0; i < count; i++) if (versions[i] == 5) return 5;
    return -1;
}

/* Param: plugin, userdata, options, count — chỉ nạp khi đủ scope fixture và cả hai TLS login. */
int mosquitto_plugin_init(mosquitto_plugin_id_t *plugin, void **userdata,
                          struct mosquitto_opt *options, int count)
{
    static const char hex[] = "0123456789abcdef-";
    static const char digits[] = "0123456789";
    static const char alnum[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    *userdata = NULL;
    struct fixture *f = calloc(1, sizeof(*f));
    if (!f) return MOSQ_ERR_NOMEM;
    (void)options;
    (void)count;
    f->plugin = plugin;
    /* Chỉ metadata không bí mật của fixture; chứng thư thuộc service libpq riêng. */
    f->slot = getenv("AIMS_FIXTURE_SLOT");
    f->term = getenv("AIMS_FIXTURE_TERM");
    f->incarnation = getenv("AIMS_FIXTURE_INCARNATION");
    f->workspace = getenv("AIMS_FIXTURE_WORKSPACE");
    f->device = getenv("AIMS_FIXTURE_DEVICE");
    f->principal = getenv("AIMS_FIXTURE_PRINCIPAL");
    f->alias = getenv("AIMS_FIXTURE_ALIAS");
    f->generation = getenv("AIMS_FIXTURE_GENERATION");
    int ready = token(f->slot, "abcdefghijklmnopqrstuvwxyz0123456789-") &&
        token(f->term, digits) && token(f->generation, digits) &&
        token(f->incarnation, hex) && strlen(f->incarnation) == 36 &&
        token(f->workspace, hex) && strlen(f->workspace) == 36 &&
        token(f->device, hex) && strlen(f->device) == 36 &&
        token(f->principal, hex) && strlen(f->principal) == 36 &&
        token(f->alias, alnum) && strlen(f->alias) == 22;
    if (ready) {
        f->control = connect_cert("ingress-fixture-control");
        f->producer = connect_cert("ingress-fixture-producer");
        if (getenv("AIMS_FIXTURE_STORED")) {
            f->publisher = connect_cert("ingress-fixture-publisher");
            ready = f->publisher != NULL;
            snprintf(f->receipt_topic, sizeof(f->receipt_topic), "iot/v1/devices/%s/receipts", f->device);
        }
        if (getenv("AIMS_FIXTURE_COMMAND")) {
            f->command_publisher = connect_cert("ingress-fixture-command");
            ready = ready && f->command_publisher != NULL;
            snprintf(f->command_topic, sizeof(f->command_topic), "iot/v1/devices/%s/commands", f->device);
        }
    }
    size_t i = 0;
    if (ready && f->control && f->producer) {
        for (; i < sizeof(events)/sizeof(events[0]); i++)
            if (mosquitto_callback_register(plugin, events[i], callback, NULL, f) != MOSQ_ERR_SUCCESS) break;
        if (i == sizeof(events)/sizeof(events[0])) {
            *userdata = f;
            return MOSQ_ERR_SUCCESS;
        }
    }
    while (i > 0) mosquitto_callback_unregister(plugin, events[--i], callback, NULL);
    if (f->control) PQfinish(f->control);
    if (f->producer) PQfinish(f->producer);
    if (f->publisher) PQfinish(f->publisher);
    if (f->command_publisher) PQfinish(f->command_publisher);
    free(f);
    return MOSQ_ERR_INVAL;
}

/* Param: userdata — gỡ callback và đóng cả hai kết nối PostgreSQL khi dừng broker fixture. */
int mosquitto_plugin_cleanup(void *userdata, struct mosquitto_opt *options, int count)
{
    struct fixture *f = userdata;
    (void)options;
    (void)count;
    /* Broker vẫn có thể gọi cleanup sau init lỗi và chưa cấp userdata. */
    if (!f) return MOSQ_ERR_SUCCESS;
    for (size_t i = 0; i < sizeof(events)/sizeof(events[0]); i++)
        mosquitto_callback_unregister(f->plugin, events[i], callback, NULL);
    if (f->control) PQfinish(f->control);
    if (f->producer) PQfinish(f->producer);
    if (f->publisher) PQfinish(f->publisher);
    if (f->command_publisher) PQfinish(f->command_publisher);
    free(f);
    return MOSQ_ERR_SUCCESS;
}
