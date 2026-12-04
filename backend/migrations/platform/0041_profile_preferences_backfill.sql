/* Bổ sung UTC/revision 1 cho account cũ chưa có tùy chọn hiển thị.
 * Quét bảng users một lần khi triển khai; chỉ khóa các hàng ghi mới và kiểm tra
 * khóa ngoại liên quan. Conflict giữ nguyên tùy chọn hiện có cả khi gặp ghi đồng thời.
 * Không đổi mốc thời gian nghiệp vụ, lịch đã publish hoặc timezone mặc định workspace.
 */
INSERT INTO public.user_preferences (user_id)
SELECT user_id FROM public.users
ON CONFLICT (user_id) DO NOTHING;
