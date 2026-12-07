// iPad 取源顺序：openhongguo → App 签名接口 → 官网公开兜底（桌面 sdk 子进程不可用，已移除）。
const SOURCE_IDS = Object.freeze(['openhongguo', 'app', 'web']);
let activeOrder = [...SOURCE_IDS];

function normalizeSourceOrder(input) {
  const order = [];
  for (const id of Array.isArray(input) ? input.map(String) : []) if (SOURCE_IDS.includes(id) && !order.includes(id)) order.push(id);
  for (const id of SOURCE_IDS) if (!order.includes(id)) order.push(id);
  return order;
}
function setSourceOrder(value) { activeOrder = normalizeSourceOrder(value); return [...activeOrder]; }
function getSourceOrder() { return [...activeOrder]; }

module.exports = { SOURCE_IDS, normalizeSourceOrder, setSourceOrder, getSourceOrder };
