# Chỉ build plugin bằng musl của cùng image đã pin. Broker runtime không cần toolchain.
FROM eclipse-mosquitto@sha256:fa12172a051310efe5bcb7a6a11b77bd5faacb82cbacd7742aa758bf024fd8e4 AS compiler
RUN apk add --no-cache gcc musl-dev
ADD --checksum=sha256:ca30b26ccd3041c0e11fc407fe4f2e62bc445e8d8dea94a083cc60c09bd5ea30 https://mosquitto.org/files/source/mosquitto-2.1.4.tar.gz /tmp/mosquitto.tar.gz
RUN tar -xzf /tmp/mosquitto.tar.gz -C /tmp mosquitto-2.1.4/include
COPY presence_provenance.c /tmp/presence_provenance.c
RUN cc -std=c11 -Wall -Wextra -Werror -O2 -fPIC -shared -I /tmp/mosquitto-2.1.4/include -o /presence_provenance.so /tmp/presence_provenance.c

# Export đúng binary thử nghiệm vào thư mục tạm, không gắn tag image riêng.
FROM scratch
COPY --from=compiler /presence_provenance.so /presence_provenance.so
