// n8n Code node — alert when the WAN address changes.
//
// Preceded by an HTTP Request node returning { ip } (e.g. an "what is my IP"
// API). The previous value is kept in workflow static data.
//
// Static data only persists for PUBLISHED workflows on a trigger. Manual test
// runs do not save it, which makes this look broken while testing.

const ip = $json.ip;
if (!ip) return [];

const store = $getWorkflowStaticData('global');
const previous = store.ip;
store.ip = ip;

if (!previous || previous === ip) return [];   // first run, or no change

return [{ json: { message:
  `🌐 **Public IP changed**\n**Before:** \`${previous}\`\n**Now:** \`${ip}\`\n` +
  `Dynamic DNS should follow within minutes; VPN clients use the hostname, not the IP.`
} }];
