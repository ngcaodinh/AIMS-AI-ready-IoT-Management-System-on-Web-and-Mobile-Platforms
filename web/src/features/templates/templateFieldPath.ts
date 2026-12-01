/**
 * Ánh xạ JSON Pointer từ lỗi validation của API thật sang ID control trong live TemplateEditor.
 * Input
 * Param: path — đường dẫn JSON Pointer trong `details.fieldErrors[].path`.
 * Output: ID DOM của control được hỗ trợ hoặc ID Error Summary nếu không có control tương ứng.
 */
export function liveFieldPathToElementId(path: string): string {
  if (path === '/name') return 'tpl-field-name';
  if (path === '/model') return 'tpl-field-model';
  if (path === '/streams') return 'tpl-streams-add';
  if (path === '/commands') return 'tpl-commands-add';

  const parts = path.split('/').filter(Boolean);
  if (parts[0] === 'streams' && /^\d+$/.test(parts[1] ?? '')) {
    const streamIndex = parts[1];
    if (parts.length === 2) return `tpl-stream-${streamIndex}-key`;

    const fieldName = parts[2];
    if (parts.length === 3 && fieldName === 'mode') {
      return `tpl-stream-${streamIndex}-direction`;
    }
    const streamFieldIds: Record<string, string> = {
      key: 'key',
      type: 'type',
      channelKind: 'channelKind',
      direction: 'direction',
      unit: 'unit',
      min: 'min',
      max: 'max',
      default: 'default',
    };
    if (parts.length === 3 && streamFieldIds[fieldName]) {
      return `tpl-stream-${streamIndex}-${streamFieldIds[fieldName]}`;
    }
    if (fieldName === 'enumValues' && parts.length === 3) {
      return `tpl-stream-${streamIndex}-enumValues-add`;
    }
    if (fieldName === 'enumValues' && parts.length === 4 && /^\d+$/.test(parts[3])) {
      return `tpl-stream-${streamIndex}-enumValues-${parts[3]}`;
    }
  }

  if (parts[0] === 'commands' && /^\d+$/.test(parts[1] ?? '')) {
    const commandIndex = parts[1];
    if (parts.length === 2 || (parts.length === 3 && parts[2] === 'stream')) {
      return `tpl-command-${commandIndex}-stream`;
    }
    if (parts.length === 3 && parts[2] === 'safeValue') {
      return `tpl-command-${commandIndex}-safeValue`;
    }
  }

  return 'tpl-error-summary';
}
