import 'package:flutter/material.dart';

/// Form create rời khỏi cây widget ngay khi phiên hoặc epoch thay đổi.
final class WorkspaceCreateForm extends StatefulWidget {
  /// Nhận hai intent của host, không sở hữu phiên hay tự gọi API.
  const WorkspaceCreateForm({
    super.key,
    required this.onCancel,
    required this.onSubmit,
  });

  final VoidCallback onCancel;
  final Future<void> Function(String, String, String) onSubmit;

  /// Output: bản nháp chỉ sống trong form của epoch hiện hành.
  @override
  State<WorkspaceCreateForm> createState() => _WorkspaceCreateFormState();
}

class _WorkspaceCreateFormState extends State<WorkspaceCreateForm> {
  final _form = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _description = TextEditingController();
  final _timezone = TextEditingController(text: 'UTC');
  bool _submitted = false;

  /// Hủy controller để không giữ tên/mô tả qua phiên khác.
  @override
  void dispose() {
    _name.dispose();
    _description.dispose();
    _timezone.dispose();
    super.dispose();
  }

  /// Kiểm tra ràng buộc cơ bản rồi phát một intent; server vẫn kiểm NFC và tzdb.
  Future<void> _submit() async {
    if (_submitted || !_form.currentState!.validate()) return;
    _submitted = true;
    await widget.onSubmit(_name.text, _description.text, _timezone.text);
  }

  /// Hiện các trường đã duyệt trong vùng cuộn để dùng được với bàn phím Android.
  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,

    /// Back hệ thống hủy bản nháp, không đóng ứng dụng.
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) widget.onCancel();
    },
    child: Scaffold(
      appBar: AppBar(title: const Text('Tạo workspace')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Form(
              key: _form,
              child: ListView(
                padding: const EdgeInsets.all(24),
                children: [
                  TextFormField(
                    key: const ValueKey('workspace-create-name'),
                    controller: _name,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(
                      labelText: 'Tên workspace',
                    ),

                    /// Nhắc nhập tên trước khi gửi, không thay kiểm Unicode ở API.
                    validator: (value) => value!.trim().isEmpty
                        ? 'Hãy nhập tên workspace.'
                        : null,
                  ),
                  const SizedBox(height: 16),
                  TextFormField(
                    controller: _description,
                    maxLines: 3,
                    decoration: const InputDecoration(
                      labelText: 'Mô tả (tùy chọn)',
                    ),

                    /// Chặn mô tả dài hơn giới hạn tính theo code point.
                    validator: (value) => value!.runes.length > 500
                        ? 'Mô tả tối đa 500 ký tự.'
                        : null,
                  ),
                  const SizedBox(height: 16),
                  TextFormField(
                    controller: _timezone,
                    autocorrect: false,
                    decoration: const InputDecoration(
                      labelText: 'Múi giờ IANA',
                      helperText: 'Ví dụ: UTC hoặc Asia/Bangkok',
                    ),

                    /// Catalogue IANA do backend xác thực; form chỉ yêu cầu có giá trị.
                    validator: (value) =>
                        value!.trim().isEmpty ? 'Hãy nhập múi giờ.' : null,
                  ),
                  const SizedBox(height: 24),
                  FilledButton(
                    key: const ValueKey('workspace-create-submit'),
                    onPressed: _submit,
                    child: const Text('Tạo workspace'),
                  ),
                  TextButton(
                    onPressed: widget.onCancel,
                    child: const Text('Hủy'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
