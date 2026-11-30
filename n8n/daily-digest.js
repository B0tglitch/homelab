// n8n Code node — daily health digest.
//
// Two HTTP Request nodes run before this one, both authenticated with a
// scoped Proxmox API token (never root credentials):
//   "status"    GET /api2/json/nodes/<node>/status
//   "resources" GET /api2/json/cluster/resources?type=vm
// Note: `type=lxc` is not a valid filter on /cluster/resources (only
// vm|storage|node|sdn), so containers are filtered here instead.
// The Proxmox API wraps every payload in `data`.

const st  = $('status').first().json.data;
const res = $('resources').first().json.data.filter(r => r.type === 'lxc');

const gb  = b => Math.round(b / 1073741824 * 10) / 10;
const pct = (a, b) => Math.round(a / b * 100);

// Containers that are expected to be stopped part of the time.
const MAY_BE_STOPPED = ['demos'];

const running = res.filter(c => c.status === 'running');
const stopped = res.filter(c => c.status !== 'running');
const ram  = pct(st.memory.used, st.memory.total);
const disk = pct(st.rootfs.used, st.rootfs.total);
const swap = st.swap ? st.swap.used : 0;

const detail = [...running]
  .sort((a, b) => b.mem - a.mem)
  .map(c => `${c.name.padEnd(10)} ${String(gb(c.mem)).padStart(4)} GB  ${(c.cpu * 100).toFixed(1).padStart(5)}% CPU`);

const warnings = [];
if (ram  > 85) warnings.push(`RAM at ${ram}%`);
if (disk > 80) warnings.push(`Root disk at ${disk}%`);
if (swap > 512 * 1048576) warnings.push(`Swap in use: ${gb(swap)} GB`);
stopped.filter(c => !MAY_BE_STOPPED.includes(c.name))
       .forEach(c => warnings.push(`Container stopped: ${c.name}`));

const message = [
  '☀️ **Homelab — daily digest**',
  '',
  `Uptime: ${Math.floor(st.uptime / 86400)} days`,
  `CPU: ${(st.cpu * 100).toFixed(1)}%  ·  load ${st.loadavg[0]}`,
  `RAM: ${gb(st.memory.used)} / ${gb(st.memory.total)} GB (${ram}%)`,
  `Root disk: ${gb(st.rootfs.used)} / ${gb(st.rootfs.total)} GB (${disk}%)`,
  `Containers: ${running.length} running, ${stopped.length} stopped`,
  '',
  '```',
  ...detail,
  '```',
  warnings.length ? '⚠️ ' + warnings.join('\n⚠️ ') : '✅ All normal',
].join('\n');

return [{ json: { message } }];
