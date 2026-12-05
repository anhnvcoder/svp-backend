# Phụ lục ADR-0092: `KafkaConsumerLagHigh` page khi consumer group không tiến hay backlog tăng, không khi chỉ có lag

Phụ lục của [ADR-0092](../0092-kafka-lag-alert-progress.md): số đo của AMP stg quanh page ngày 2026-12-05, lệnh tính,
chuỗi lag từng partition và các phép thử luật. Đây là lịch sử, nên giữ ngày và giờ UTC của lúc đo.

## Số đo ở buổi stg 2026-12-05

Lượt k6 bậc 1: bắt đầu 04:47:48Z, k6 xong 04:59:55Z, mốc kết thúc của buổi 05:00:21Z; một pod engagement-service, topic
`engagement.views.v1` 3 partition. Chuỗi đọc từ workspace AMP của stg, 04:40–05:15Z, bước 15 s (receiver
`kafka_metrics` đọc mỗi 15 s); luật trên AMP đánh giá mỗi 30 s ([ADR-0080](../0080-amp-rule-interval-stg.md)).

| Đại lượng | Giá trị | Nguồn |
| --- | --- | --- |
| Ghi (lượt xem k6 gửi) | 2 850 request, 4,31/giây trung bình cả lượt | summary k6, route `/videos/{video_id}/views` |
| Đọc | ~5,0/giây quãng 04:51:30–04:59:00Z, đỉnh 5,11/giây, > 0 từ 04:49:15Z tới 05:00:30Z; tích phân ~2 839 record | `sum(rate(kafka_consumer_group_offset_ratio{group="engagement-service"}[1m])) by (topic)` |
| Lag lớn nhất mỗi partition | 5, 2, 4 record | `max(kafka_consumer_group_lag_ratio{group="engagement-service"}) by (topic,partition)` |
| Mẫu có lag > 0 mỗi partition | 20, 17, 23 trên 141; dài nhất liên tục 4, 3, 5 mẫu | cùng chuỗi |
| `max` qua partition (đầu vào luật cũ) | > 0 ở 37 mẫu, dài nhất 13 mẫu liền (3 phút 15 s) | cùng chuỗi |
| Backlog (tổng ba partition) | lớn nhất 5, trung bình 2,8 ở quãng ổn định | cùng chuỗi |
| Lag về 0 | mẫu cuối > 0 lúc 04:59:45Z, mọi partition 0 từ 05:00:00Z (5 s sau khi k6 xong) | cùng chuỗi |
| `ALERTS` | pending 04:50:00–04:59:45Z (có quãng ngắt), firing 04:54:30–05:00:15Z | `ALERTS{alertname="KafkaConsumerLagHigh"}` |
| Replica, CPU | 1 replica; CPU tối đa 0,021 core | `kube_deployment_status_replicas_available`, `container_cpu_usage_seconds_total` |

Thông báo của Alertmanager trong AMP: firing 04:55:53Z, resolved 05:05:53Z, trễ hơn `ALERTS` vì `group_wait`,
`group_interval` và `rule_query_offset` của AMP.

Không có trong workspace: `kafka_partition_current_offset*` (receiver không bật scraper `topics`), nên tốc độ ghi lấy từ
k6, không từ broker. `kafka_consumer_group_members` có, nhưng truy vấn lúc đọc dùng sai tên (`_ratio`) nên không có
chuỗi. Lag đầu và cuối lượt đều 0, nên tổng ghi bằng tổng đọc trong lượt: tích phân đọc ~2 839 khớp 2 850 lượt xem của
k6, sai số do ngoại suy của `rate`.

Consumer của engagement-service gom lô tới 5 000 record hay 1 s, mỗi lô một transaction, commit offset sau lô. Ở ~1,7
record/giây mỗi partition, lúc receiver đọc thường có 0–5 record chờ lần commit kế: lag dao động, không tích lại.

Lệnh tính: `query_range` của AMP (ký SigV4, 04:40–05:15Z, `step=15s`) với các biểu thức ở cột Nguồn, rồi `jq` trên JSON
trả về: tích phân tốc độ đọc (tổng giá trị × 15 s), giá trị lớn nhất, số mẫu > 0 và chuỗi > 0 dài nhất của từng
partition, `max` và tổng qua partition.

## Chuỗi lag dùng trong bộ test

Ca "Steady traffic a consumer keeps up with" của `svp-alerts.test.yaml` phát lại 141 mẫu lag thật của ba partition
(04:40:00Z là 0 s). Offset từng partition là số dựng: workspace chỉ có tốc độ đọc theo topic, nên offset tăng đều 25 mỗi
mẫu ở quãng đọc > 0 (04:49:15–05:00:30Z) và đứng ngoài quãng đó. Kết luận không phụ thuộc số dựng này: partition dài
nhất chỉ có 5 mẫu lag > 0 liền, nhánh "đứng" cần 9.

## Phép thử luật

Cùng image promtool của `make slo-check` (`grafana/otel-lgtm`), không mạng.

| Phép thử | Kết quả |
| --- | --- |
| Luật cũ (`main` trước ADR này) trên chuỗi phát lại, chu kỳ 15 s | cháy ở 840 s, 900 s, 1 170 s (04:54:00, 04:55:00, 04:59:30Z) |
| Như trên, chu kỳ 30 s | cháy ở cùng ba mốc |
| Luật mới, mọi ca Kafka, chu kỳ 15 s | đạt: phát lại và tải nặng không cháy; partition kẹt cháy ở 195 s (lag từ 60 s); 0 member cháy ở 255 s (offset đứng từ 105 s); backlog tăng từ 600 s cháy ở 1 185 s |
| Luật mới, chu kỳ 30 s | không ca "không cháy" nào cháy; ba mốc cháy 195 s, 255 s, 1 185 s nằm giữa hai lần đánh giá, cháy ở lần kế (210 s, 270 s, 1 200 s) |
