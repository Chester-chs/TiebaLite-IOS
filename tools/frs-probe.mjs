// 匿名探测贴吧吧页帖子列表接口（/c/f/frs/page，protobuf 通道），参数照 App 的
// TiebaForumFeedAPI.fetchRawPageData + TiebaForumAPI.commonRequest 原样拼。
// 不带任何账号信息（没有 BDUSS / STOKEN），client id / cuid 现场随机生成。
// 用法：node frs-probe.mjs
const BOUNDARY = "--------7da3d81520810*";

// ---- 最小 protobuf 编码（proto3：默认值不写） ----
function varint(n) {
  let v = BigInt.asUintN(64, BigInt(n));
  const out = [];
  do {
    let b = Number(v & 0x7fn);
    v >>= 7n;
    if (v > 0n) b |= 0x80;
    out.push(b);
  } while (v > 0n);
  return Buffer.from(out);
}
const tag = (field, wire) => varint((field << 3) | wire);
const fInt = (field, n) => (n === 0 ? Buffer.alloc(0) : Buffer.concat([tag(field, 0), varint(n)]));
function fStr(field, s) {
  if (!s) return Buffer.alloc(0);
  const b = Buffer.from(s, "utf8");
  return Buffer.concat([tag(field, 2), varint(b.length), b]);
}
function fDouble(field, d) {
  if (d === 0) return Buffer.alloc(0);
  const b = Buffer.alloc(8);
  b.writeDoubleLE(d);
  return Buffer.concat([tag(field, 1), b]);
}
const fMsg = (field, b) => Buffer.concat([tag(field, 2), varint(b.length), b]);

// ---- 最小 protobuf 解码：返回 [{field, wire, value}] ----
function decode(buf) {
  const out = [];
  let i = 0;
  const readVarint = () => {
    let shift = 0n, v = 0n;
    for (;;) {
      const b = buf[i++];
      v |= BigInt(b & 0x7f) << shift;
      if (!(b & 0x80)) break;
      shift += 7n;
    }
    return v;
  };
  while (i < buf.length) {
    const key = Number(readVarint());
    const field = key >> 3, wire = key & 7;
    if (wire === 0) out.push({ field, wire, value: readVarint() });
    else if (wire === 1) { out.push({ field, wire, value: buf.subarray(i, i + 8) }); i += 8; }
    else if (wire === 5) { out.push({ field, wire, value: buf.subarray(i, i + 4) }); i += 4; }
    else if (wire === 2) {
      const len = Number(readVarint());
      out.push({ field, wire, value: buf.subarray(i, i + len) });
      i += len;
    } else throw new Error("unsupported wire type " + wire);
  }
  return out;
}

function commonRequest(version, clientId, cuid) {
  const now = Date.now();
  const d = new Date();
  const eventDay = `${d.getFullYear()}${d.getMonth() + 1}${String(d.getDate()).padStart(2, "0")}`;
  return Buffer.concat([
    fInt(1, 2), fStr(2, version), fStr(3, clientId), fStr(5, clientId), fStr(6, "1020031h"),
    fStr(7, cuid), fInt(8, now), fStr(9, "SM-G9910"), fInt(12, 1), fStr(24, "1.0.3"),
    fStr(25, "31"), fStr(26, "samsung"), fStr(28, "3.0.0"), fStr(32, cuid), fStr(35, cuid),
    fStr(36, clientId), fInt(37, 1170), fInt(38, 2532), fDouble(39, 3), fStr(42, "2.34.0"),
    fStr(43, "3340042"), fStr(44, "1038000"), fInt(49, now), fInt(50, now - 86400000 * 30),
    fInt(51, now - 86400000), fStr(53, eventDay), fInt(55, 1), fInt(57, 1),
    fStr(62, `tieba/${version}`), fInt(63, 1),
  ]);
}

async function probe({ label, kw, sortType, rn, version, rnNeed = 30, emptyClientId = false }) {
  const clientId = emptyClientId ? "" : `wappc_${Date.now()}_${Math.floor(Math.random() * 1000)}`;
  const cuid = `wappc_${Date.now()}_${Math.floor(Math.random() * 0xffffffff).toString(16)}`;
  const encodedKw = encodeURIComponent(kw);
  const data = Buffer.concat([
    fStr(1, encodedKw), fInt(2, rn), fInt(3, rnNeed), fInt(8, 1), fInt(11, 1170), fInt(12, 2532),
    fDouble(13, 3), fInt(14, 2), fInt(15, 1), fStr(16, "recom_flist"),
    fMsg(39, commonRequest(version, clientId, cuid)), fInt(47, sortType), fInt(49, 1),
  ]);
  const proto = fMsg(1, data);
  const body = Buffer.concat([
    Buffer.from(`--${BOUNDARY}\r\nContent-Disposition: form-data; name="data"; filename="file"\r\n\r\n`),
    proto,
    Buffer.from(`\r\n--${BOUNDARY}--\r\n`),
  ]);
  const headers = {
    "User-Agent":
      "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/135.0.0.0 Mobile Safari/537.36 tieba/12.64.1.1",
    "Accept-Language": "zh-CN,zh;q=0.9",
    "x_bd_data_type": "protobuf",
    Charset: "UTF-8",
    Cookie: `ka=open; CUID=${cuid}; TBBRAND=SM-G9910`,
    cuid, cuid_galaxy2: cuid, cuid_galaxy3: cuid, c3_aid: cuid, client_type: "2",
    forum_name: encodedKw,
    "Content-Type": `multipart/form-data; boundary=${BOUNDARY}`,
  };
  const started = Date.now();
  let line = `${label.padEnd(34)} `;
  try {
    const res = await fetch("https://tiebac.baidu.com/c/f/frs/page?cmd=301001&format=protobuf", {
      method: "POST", headers, body, signal: AbortSignal.timeout(20000),
    });
    const buf = Buffer.from(await res.arrayBuffer());
    line += `HTTP ${res.status}  ${String(buf.length).padStart(7)} 字节  ${Date.now() - started}ms  `;
    const top = decode(buf);
    const err = top.find((f) => f.field === 1 && f.wire === 2);
    let code = 0n, msg = "";
    if (err) {
      for (const f of decode(err.value)) {
        if (f.field === 1 && f.wire === 0) code = f.value;
        if (f.field === 2 && f.wire === 2) msg = f.value.toString("utf8");
      }
    }
    const dataRes = top.find((f) => f.field === 2 && f.wire === 2);
    const inner = dataRes ? decode(dataRes.value) : [];
    const threads = inner.filter((f) => f.field === 7 && f.wire === 2);
    line += `错误码 ${code}${msg ? `（${msg}）` : ""}  帖子 ${threads.length} 条  有吧信息 ${inner.some((f) => f.field === 2) ? "是" : "否"}`;
    console.log(line);
    console.log("      数据字段：" + inner.map((f) => `#${f.field}(${f.wire === 2 ? f.value.length + "B" : f.value})`).join(" "));
    for (const t of threads.slice(0, 3)) {
      const title = decode(t.value).find((f) => f.field === 3 && f.wire === 2);
      if (title) console.log(`      · ${title.value.toString("utf8").slice(0, 40)}`);
    }
  } catch (e) {
    console.log(line + `请求失败：${e.name} ${e.cause?.code ?? e.message}`);
  }
}

const OLD = "12.64.1.1", NEW = "22.9.1.0";
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
for (const kw of ["iphone", "steam"]) {
  await probe({ label: `${kw} 探板块 rn1 无client_id`, kw, sortType: -1, rn: 1, rnNeed: 1, version: OLD, emptyClientId: true });
  await sleep(3000);
  await probe({ label: `${kw} 最新 rn45 无client_id`, kw, sortType: 0, rn: 45, version: OLD, emptyClientId: true });
  await probe({ label: `${kw} 最新 rn45 有client_id`, kw, sortType: 0, rn: 45, version: OLD });
  await probe({ label: `${kw} 热门 rn45 有client_id`, kw, sortType: -1, rn: 45, version: OLD });
}
