# KafkaConsumerLagHigh

- Severity: `page`. Rule: `deploy/observability/prometheus/rules/svp-alerts.yaml`, hai biến thể cùng tên, nhãn
  `group` cho biết group.
- Chuẩn bị biến `PROM`, `AM`, hàm `dc`: [README](README.md#chuẩn-bị-trong-terminal). Lệnh Kafka đi qua `svp-kafka` (Kafka CLI
  của image `apache/kafka`, đăng nhập `svp-admin`, [ADR-0053](../adr/0053-msk-elasticache-valkey.md) §13): compose trong container
  `kafka`, k3d và EKS trong Deployment `svp-ops` của namespace `svp-data`.

## Ý nghĩa và tác động tới người dùng

Consumer group không theo kịp: không tiến, hay backlog tăng mãi. Số lấy từ broker: receiver `kafka_metrics` của
Collector đọc mỗi 15 s bằng user `svp-otelcol` lag (`kafka_consumer_group_lag_ratio`) và offset đã commit
(`kafka_consumer_group_offset_ratio`) của từng partition, cùng tổng lag mỗi topic (`kafka_consumer_group_lag_sum_ratio`);
tên Prometheus có hậu tố `_ratio` vì receiver ghi đơn vị `1` ([ADR-0092](../adr/0092-kafka-lag-alert-progress.md)).

Lag > 0 một mình không phải tín hiệu: consumer theo kịp vẫn luôn có vài record chờ lần commit kế khi traffic đều
(engagement-service gom lô tới 1 s). Biến thể 1 cháy theo một trong hai nhánh; nhãn của cảnh báo không nói nhánh nào,
lệnh tách ở "Kiểm tra nhanh":

- **Đứng:** một partition có lag > 0 mà offset đã commit không đổi ở mọi mẫu của 2 phút (cửa sổ 140 s, ít nhất 9
  mẫu). Bắt cả một record kẹt mãi, và consumer chết: group 0 member không commit gì, offset đứng.
- **Tụt lại:** offset vẫn tiến nhưng backlog của một topic tăng: mọi mẫu của 5 phút gần nhất cao hơn trung bình 5 phút
  trước, và 5 phút trước cũng thế so với 5 phút trước nữa. Cháy khoảng 10 phút sau khi backlog bắt đầu tăng; lag dao
  động quanh một mức, hay traffic nhảy lên một lần, không cháy.

| Biến thể | Group | Cháy khi | Đọc topic | Người dùng thấy khi kẹt |
| --- | --- | --- | --- | --- |
| 1 | `video-service` | Đứng 2 m hay tụt lại ~10 m | `media.transcodes.v1` | Video đứng `PROCESSING`, không thành `READY`/`FAILED`; `VideoReadyLatencyBudgetBurn` cháy theo |
| 1 | `feed-service` | Đứng 2 m hay tụt lại ~10 m | `video.lifecycle.v1`, `user.follows.v1` | Video mới không vào feed following, follow/unfollow không đổi feed (NFR độ tươi 10 s) |
| 1 | `engagement-service` | Đứng 2 m hay tụt lại ~10 m | `engagement.views.v1` | Lượt xem không tăng trong `stats` |
| 2 | `media-worker` | Lag > 0 suốt 20 m | `video.lifecycle.v1` | Video không được transcode; 20 phút vì một lần transcode hợp lệ giữ record tới 15 phút |

Nếu broker chết hay Collector không đọc được broker (mật khẩu, CA, NetworkPolicy), metric mất và cảnh báo **không** cháy (hay tự
hết): không có cảnh báo lag không có nghĩa là pipeline chạy. Collector đọc được broker khi
`time() - timestamp(kafka_brokers{kafka_cluster_alias="svp"})` dưới 120 s; partition mà group chưa commit lần nào không có lag.

## Kiểm tra nhanh (5 phút)

Compose (`<group>` là nhãn `group` của cảnh báo):

```sh
curl -sG "$AM/api/v2/alerts" --data-urlencode 'filter=alertname="KafkaConsumerLagHigh"' | jq -c '.[] | [.labels.group, .status.state, .startsAt]'
# STATE, #MEMBERS: 0 là consumer không chạy
dc exec -T kafka /opt/svp/bin/svp-kafka consumer-groups --describe --group feed-service --state
# từng partition: CURRENT-OFFSET so với LOG-END-OFFSET, cột LAG
dc exec -T kafka /opt/svp/bin/svp-kafka consumer-groups --describe --group feed-service
make ps
# lỗi tạm đang thử lại, record vào DLQ, lỗi fetch
make logs SVC=feed-service | grep -E 'kafka handler failed, retrying|dead-letter|kafka fetch error'
# lag theo group và topic
curl -sG "$PROM/api/v1/query" --data-urlencode 'query=max by (group, topic) (kafka_consumer_group_lag_sum_ratio)' | jq -c '.data.result[] | [.metric.group, .metric.topic, .value[1]]'
# nhánh "đứng": partition có số lần offset đổi trong 140 s là 0 mà lag > 0
curl -sG "$PROM/api/v1/query" --data-urlencode 'query=changes(kafka_consumer_group_offset_ratio{group="feed-service"}[140s])' | jq -c '.data.result[] | [.metric.topic, .metric.partition, .value[1]]'
# nhánh "tụt lại": tổng lag mỗi topic 5 phút gần nhất (thấp nhất) so với 5 phút trước (trung bình)
curl -sG "$PROM/api/v1/query" --data-urlencode 'query=min_over_time(kafka_consumer_group_lag_sum_ratio{group="feed-service"}[5m]) - avg_over_time(kafka_consumer_group_lag_sum_ratio{group="feed-service"}[5m] offset 5m)' | jq -c '.data.result[] | [.metric.topic, .value[1]]'
```

k3d (EKS: cùng lệnh với context của cluster EKS, người học chạy):

```sh
kubectl --context k3d-svp -n svp-data exec deploy/svp-ops -c kafka -- /opt/svp/bin/svp-kafka consumer-groups --describe --group feed-service --state
kubectl --context k3d-svp -n svp-data exec deploy/svp-ops -c kafka -- /opt/svp/bin/svp-kafka consumer-groups --describe --group feed-service
kubectl --context k3d-svp -n svp get pods -l app.kubernetes.io/name=feed-service
kubectl --context k3d-svp -n svp logs -l app.kubernetes.io/name=feed-service --since=30m --tail=2000 | grep -E 'kafka handler failed, retrying|dead-letter|kafka fetch error'
# media-worker: KEDA scale theo lag, tối đa 2 replica (ADR-0017)
kubectl --context k3d-svp -n svp get scaledobject media-worker
kubectl --context k3d-svp -n svp get hpa
```

Dashboard `svp-pipeline`: "Consumer lag by group (max over partitions)", "Consumer lag by group and topic", "Video CompleteUpload →
READY / FAILED p50 / p95", "Transcode duration p50 / p95".

## Nguyên nhân thường gặp

1. **Consumer không chạy**: `#MEMBERS` 0, container dừng hay pod CrashLoopBackOff.
2. **Handler lỗi tạm và đang thử lại**: log `kafka handler failed, retrying` lặp với cùng offset; thường do phụ thuộc chết
   (Postgres của service, object store `s3` với media-worker và video-service). Hết số lần thử thì record vào DLQ
   ([kafka-dlq-records.md](kafka-dlq-records.md)) và lag tự hết.
3. **Xử lý chậm hơn tốc độ vào** (thường là media-worker): burst upload, máy bận CPU. Số tham chiếu: một video 60 s 1080p tới
   `READY` 41,5–41,7 s trên compose `core`, p50 54,8 s trên `OBS=lgtm` (`measure-ready N=5` của bài lab `drills/` của `svp-labs`); trên k3d lúc
   máy chạy pin và Low Power Mode một video mất 91–253 s.
4. **Rebalance liên tục**: pod bị restart lặp (probe, OOM), group không giữ được partition.

## Giảm thiểu

- Consumer dừng: compose `make up OBS=lgtm` (hay `dc start <service>`); k3d
  `kubectl --context k3d-svp -n svp rollout restart deployment/<service>`.
- Phụ thuộc chết: khôi phục phụ thuộc trước; consumer tự xử lý tiếp, không cần restart.
- media-worker chậm vì burst: chờ, hàng đợi được rút theo thứ tự; trên máy 16 GB **không** nâng `maxReplicaCount` quá 2 (k3s
  server chết khi 3 worker cùng transcode, [k3s-server-down-under-transcode.md](k3s-server-down-under-transcode.md)). Cắm
  sạc, tắt Low Power Mode.
- **Không** `consumer-groups --reset-offsets` để bỏ qua record: mất event (video không bao giờ `READY`, follow không vào feed). Bỏ qua record là
  quyết định leo thang.

## Khôi phục và xác nhận

```sh
# compose; k3d: thay `dc exec -T kafka` bằng `kubectl --context k3d-svp -n svp-data exec deploy/svp-ops -c kafka --`
dc exec -T kafka /opt/svp/bin/svp-kafka consumer-groups --describe --group feed-service --state
dc exec -T kafka /opt/svp/bin/svp-kafka consumer-groups --describe --group feed-service | awk '$1 == "feed-service" { lag += $6 } END { print "TOTAL-LAG", lag + 0 }'
curl -sG "$AM/api/v2/alerts" --data-urlencode 'filter=alertname="KafkaConsumerLagHigh"' | jq -c '.[] | [.labels.group, .status.state]'
make smoke          # compose: upload tới READY, feed, view (LOCAL LAB ONLY)
make k8s-smoke      # k3d
```

`TOTAL-LAG` 0 và `#MEMBERS` ≥ 1. Nhánh "đứng" hết ở lần đánh giá kế khi offset tiến hay lag về 0; nhánh "tụt lại"
hết khi backlog thôi tăng. Với video-service và media-worker, mọi video kẹt phải tới `READY` hay `FAILED` (`make smoke`
chứng minh luồng mới chạy; video cũ kiểm theo id trong log).

## Leo thang

- Lag tăng mãi khi consumer chạy và log không có lỗi: nghi handler treo; lấy trace của span `process <topic>` trong Tempo
  (dashboard `svp-red`, "Recent gateway traces" hay Explore → Tempo), mở postmortem.
- Một record lỗi vĩnh viễn mà không vào DLQ (thử lại mãi với cùng offset): lỗi phân loại lỗi tạm/vĩnh viễn trong handler;
  sửa code. Bỏ qua record bằng `consumer-groups --reset-offsets` chỉ khi đã ghi lại offset và chấp nhận mất event đó, ghi vào postmortem.
- media-worker lag trên k3d kèm API server chậm hay node NotReady: chuyển sang
  [k3s-server-down-under-transcode.md](k3s-server-down-under-transcode.md).

## Liên kết

- Dashboard: `svp-pipeline`.
- ADR: [ADR-0092](../adr/0092-kafka-lag-alert-progress.md) (hai nhánh của biến thể 1),
  [ADR-0011](../adr/0011-observability-stage3.md) §8, §11; [ADR-0008](../adr/0008-async-upload-pipeline-stage2a.md)
  (pipeline upload); [ADR-0017](../adr/0017-gitops-capacity-media-worker-max2.md) (media-worker tối đa 2).
- Diễn tập gần nhất: không có diễn tập giữ group đứng 2 m hay lag 20 m để cảnh báo cháy. `drill-kill-worker` (worker bị kill giữa
  lúc transcode, video vẫn `READY` đúng một lần) và `drill-k8s-keda N=9` của bài lab `drills/` của `svp-labs` (k3d: lag đỉnh, KEDA scale lên 2 rồi về 1) tạo
  lag ngắn.
