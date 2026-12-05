# 0092. `KafkaConsumerLagHigh` page khi consumer group không tiến hay backlog tăng, không khi chỉ có lag

- Trạng thái: Chấp nhận
- Ngày: 2026-12-05
- Người quyết: AI quyết thay người học theo uỷ quyền (đề xuất thiết kế của AI được duyệt trước), từ số đo của AMP stg

## Bối cảnh và vấn đề

- [0011](0011-observability-stage3.md) §8 page `KafkaConsumerLagHigh` khi `max by (group)` lag từng partition > 0 suốt
  `for` 2 phút (media-worker 20 phút): "lag > 0 bắt cả một record kẹt".
- Ở buổi stg ngày 2026-12-05, lượt k6 bậc 1 (một pod engagement-service) làm page của group `engagement-service` cháy
  04:55:53Z, hết 05:05:53Z, dù k6 đạt mọi ngưỡng. Số đo của AMP, bảng và lệnh ở
  [phụ lục](appendix/0092-kafka-lag-alert-progress.md):
  - Ghi và đọc ngang nhau: k6 ghi 2 850 lượt xem (trung bình 4,3/giây, quãng ổn định ~5/giây); group đọc ~5,0/giây ở
    quãng ổn định, đỉnh 5,1/giây, tổng đọc ước ~2 839.
  - Lag nhỏ và không tích lại: lag mỗi partition tối đa 5, 2, 4 record, mỗi partition > 0 liên tục tối đa 5 mẫu (75 s).
    Lag mọi partition về 0 ở mẫu đầu sau khi k6 dừng (05:00:00Z, 5 s sau).
  - Dư năng lực: CPU của pod tối đa 0,02 core.
- Consumer theo kịp. Nó gom lô tới 5 000 record hay 1 s, ghi một transaction rồi commit cả lô, nên dưới traffic đều luôn
  có vài record chờ lần commit kế. `max` qua ba partition gần như luôn > 0: 13 mẫu liền (3 phút 15 s), đủ `for` 2 phút
  cả ở chu kỳ 15 s lẫn 30 s ([0080](0080-amp-rule-interval-stg.md)). Ngưỡng sai, không phải năng lực thiếu.

## Yếu tố quyết định

- Không page khi consumer theo kịp, ở mọi mức traffic và cỡ lô.
- Một record kẹt hay consumer chết vẫn page sau khoảng 2 phút, như cảnh báo cũ ([0045](0045-bounded-batch-retry.md) dựa
  vào mốc đó).
- Consumer chậm hơn producer cũng page, dù offset vẫn tiến.
- Đúng ở chu kỳ đánh giá 15 s (compose, k3d) và 30 s (AMP), chỉ dùng metric receiver `kafka_metrics` đã xuất.

## Phương án đã cân nhắc

- Ngưỡng số record (lag > N): N theo traffic và cỡ lô, bậc tải sau vượt mọi N cố định; record kẹt dưới N không bao giờ
  page.
- `for` dài hơn: traffic đều kéo dài vẫn cháy; record kẹt page muộn.
- Lag theo thời gian (giây chậm, cách của kafka-lag-exporter): cần offset cuối mỗi partition, metric receiver hiện không
  xuất (`kafka_partition_current_offset` không có trong workspace); thêm scraper `topics` và series mỗi partition.
- Chạy Burrow (LinkedIn) làm service: đúng cách đánh giá nhưng thêm một thành phần phải vận hành, đường cảnh báo thứ
  hai.
- **Đánh giá theo tiến độ offset (luật của Burrow) bằng PromQL trên metric có sẵn:** chọn.

## Kết quả quyết định

Chọn đánh giá theo tiến độ offset, vì nó tách "có lag" khỏi "không tiến" mà không cần ngưỡng số record, giữ mốc 2 phút
cho record kẹt và chỉ dùng metric đã có. Biến thể 1 (`video-service`, `feed-service`, `engagement-service`) cháy theo một
trong hai nhánh dưới đây.

1. **Đứng** (luật 2 và 4 của Burrow): một partition có lag > 0 mà offset đã commit không đổi ở mọi mẫu của 2 phút: cửa
   sổ 140 s, ít nhất 9 mẫu, mẫu mới nhất dưới 45 s, như các luật gauge của 0011 §8. Nhánh này bắt record kẹt và handler
   lặp lỗi.
2. **Tụt lại** (luật 3 của Burrow): offset vẫn tiến nhưng backlog của một topic (`kafka_consumer_group_lag_sum_ratio`)
   tăng.
   - Điều kiện: mọi mẫu của 5 phút gần nhất cao hơn trung bình 5 phút trước, và 5 phút trước cũng thế so với 5 phút
     trước nữa.
   - Lag dao động quanh một mức không có 20 mẫu liền trên trung bình; traffic nhảy một lần chỉ qua được một bước.
   - Burrow coi trạng thái này là WARNING; ở đây vẫn page, vì 10 phút backlog tăng đã làm lượt xem, feed trễ quá NFR.
3. **Group 0 member** không có nhánh riêng. Không member thì không commit, offset đứng, nên nhánh 1 cháy cùng mốc.
   Receiver vẫn xuất lag và offset của group rỗng có commit (franz-go `Lag`).
4. **media-worker giữ nguyên** (lag > 0 suốt 20 phút): số đo không chạm nó. Nó giữ một record suốt một lần transcode
   (tới 15 phút) và commit một lần, nên lag > 0 lâu là bình thường, đã có biên 20 phút.
5. **Bỏ `for`**: thời lượng đo bằng mẫu trong cửa sổ, như 0011 §8 làm với gauge. Mẫu xuất mỗi 15 s ở mọi nơi, nên mốc
   cháy như nhau ở chu kỳ 15 s và 30 s, chỉ chờ tới lần đánh giá kế; `for` đếm từ lần đánh giá đầu nên ở 30 s chậm thêm
   một chu kỳ.

### Hệ quả

- Tốt:
  - Tải đều không còn page giả. Ca phát lại số đo của buổi stg trong bộ test không cháy; luật cũ cháy trên cùng số liệu.
  - Record kẹt vẫn page 125–140 s sau mẫu lag đầu (cả cửa sổ 140 s phải có lag), consumer chậm hơn producer cũng page.
- Xấu:
  - Nhánh tụt lại cháy chậm, khoảng 10 phút sau khi backlog bắt đầu tăng.
  - Backlog tăng chậm hơn biên độ dao động của lag trong vài phút không cháy. Nó chỉ lộ khi dashboard `svp-pipeline` cho
    thấy lag cao dần.
  - Rule dài hơn: ba metric, hai nhánh, và nhãn của cảnh báo không nói nhánh nào; runbook có lệnh tách.
  - Collector mất trên 2 phút rồi về: cửa sổ chưa đủ 9 mẫu nên không page. Collector mất thì lag cũng mất, như trước.
- Xem lại khi:
  - Nhánh tụt lại cháy mà consumer theo kịp, ví dụ thang k6 tăng dần liên tục quá 10 phút.
  - Receiver xuất offset cuối partition: cân nhắc lag theo thời gian.
  - media-worker cháy giả dưới tải đều: áp nhánh 1, 2 cho nó với cửa sổ của một lần transcode.

## Xác nhận

- `make slo-check` xanh với các ca mới của `svp-alerts.test.yaml`:
  - Không cháy: lag thật của ba partition engagement-service từ AMP (04:40–05:15Z) phát lại với offset tiến; tải nặng
    lag không về 0 và traffic nhảy một lần.
  - Cháy: partition kẹt khi partition kia vẫn tiến (khi cả cửa sổ 140 s có lag); consumer chết, 0 member; backlog tăng 2 record
    mỗi 15 s.
  - Ca media-worker cũ giữ nguyên.
- Cùng số phát lại, luật cũ cháy ở chu kỳ 15 s và 30 s. Các ca Kafka ở chu kỳ 30 s chỉ lệch tới lần đánh giá kế
  (phụ lục).
- Chưa kiểm: lượt k6 bậc 1 của buổi stg kế tiếp không có page `KafkaConsumerLagHigh`.

## Hiện thực ở

- `deploy/observability/prometheus/rules/svp-alerts.yaml` (biến thể 1 của `KafkaConsumerLagHigh`, comment hai nhánh).
- `deploy/observability/prometheus/rules/svp-alerts.test.yaml` (ca của mục 1–5).
- [`docs/runbooks/kafka-consumer-lag-high.md`](../runbooks/kafka-consumer-lag-high.md) (ý nghĩa, bảng biến thể, lệnh
  tách nhánh).

## Nguồn

- Burrow, "Consumer Lag Evaluation Rules": <https://github.com/linkedin/Burrow/wiki/Consumer-Lag-Evaluation-Rules>
- OpenTelemetry Collector contrib v0.164.0, `kafkametricsreceiver`, metric:
  <https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.164.0/receiver/kafkametricsreceiver/documentation.md>
- Prometheus, hàm PromQL (`changes`, `min_over_time`, `avg_over_time`):
  <https://prometheus.io/docs/prometheus/latest/querying/functions/>

## Thông tin thêm

Phụ lục: [`appendix/0092-kafka-lag-alert-progress.md`](appendix/0092-kafka-lag-alert-progress.md) (số đo của AMP stg,
lệnh tính, chuỗi lag từng partition, phép thử luật cũ và chu kỳ 30 s).
