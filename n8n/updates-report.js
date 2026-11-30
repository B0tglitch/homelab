// n8n Code node — weekly update report.
//
// Preceded by an SSH node (key authentication, dedicated ed25519 key) that runs
// scripts/maintenance/updates-check.sh on the hypervisor and returns one JSON
// line in stdout: {"host":N,"reboot":"yes|no","containers":"name:N|name:N"}

const r = JSON.parse($json.stdout);
const rows = (r.containers || '')
  .split('|').filter(Boolean)
  .map(x => { const [name, n] = x.split(':'); return `• ${name}: ${n}`; });

const total = r.host + rows.reduce((s, x) => s + Number(x.split(': ')[1] || 0), 0);

const message = [
  '🔄 **Pending updates**',
  '',
  `**Hypervisor:** ${r.host} packages`,
  '',
  '**Containers:**',
  ...rows,
  r.reboot === 'yes' ? '\n⚠️ **Reboot required**' : '',
].join('\n');

return total === 0 && r.reboot !== 'yes' ? [] : [{ json: { message } }];
