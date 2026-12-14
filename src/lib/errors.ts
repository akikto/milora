// Database errors look like "request_limit: Your plan allows 3 open requests".
// Members see only the human part; unknown errors are shown as they are.
const KNOWN: Record<string, string> = {
  not_accepting_requests: 'This profile is not accepting requests right now.',
  duplicate_request: 'You already have an open request for this profile.',
  decline_cooldown_active: 'This member declined recently. You can ask again after the waiting period.',
  contact_info_not_allowed: 'Remove phone numbers, emails and links. Contact is shared only through Admin.',
  'privilege_escalation_denied': 'That change is not allowed. Please call Admin if you need help.',
};

export function friendlyError(raw: string | null | undefined): string {
  const text = (raw ?? '').trim();
  if (!text) return 'Something went wrong. Please try again.';
  if (/failed to fetch|network/i.test(text)) return 'No internet connection. Check your network and try again.';
  const match = /^([a-z][a-z0-9_]*):\s*(.*)$/s.exec(text);
  if (!match) return KNOWN[text] ?? text;
  const [, code, rest] = match;
  return rest.trim() || KNOWN[code] || text;
}
