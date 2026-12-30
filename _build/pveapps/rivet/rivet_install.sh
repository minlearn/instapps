###############

silent() { "$@" >/dev/null 2>&1 || { echo "Error running: $*"; echo "sth error"; exit 1; }; }

debmirror=${1:-http://archive.debian.org/debian}
echo -e "deb ${debmirror} bullseye main\ndeb ${debmirror} bullseye-updates main" > /etc/apt/sources.list # \ndeb ${debmirror}-security bullseye-security main

echo "Installing Dependencies"
silent apt-get update -y
silent apt-get install -y curl sudo mc gnupg
echo "Installed Dependencies"

cd /root

VERSION="3.1.7"
curl -fsSL -o rivet-engine "https://releases.rivet.dev/rivet/${VERSION}/engine/rivet-engine-$(uname -m)-unknown-linux-musl"
install -m 755 rivet-engine /usr/local/bin/rivet-engine
useradd --system rivet
mkdir -p /etc/rivet /var/lib/rivet/objects-primary /var/lib/rivet/storage-log
chown -R rivet:rivet /var/lib/rivet
chmod 700 /var/lib/rivet

ADMIN_TOKEN="admin_$(openssl rand -hex 32)"
LOCAL_IP=$(hostname -I | awk '{print $1}')
echo "" >~/rivit.creds
echo -e "Rivet ip: $LOCAL_IP" >>~/rivit.creds
echo -e "Rivet password: $ADMIN_TOKEN" >>~/rivit.creds

cat > /etc/rivet/config.json << EOF
{
  "auth": { "admin_token": "${ADMIN_TOKEN}" },
  "api_peer": { "advertise_address": "${LOCAL_IP}:6421" },
  "object_storage": {
    "primary": {
      "file_system": { "path": "/var/lib/rivet/objects-primary" }
    }
  },
  "storage": {
    "log_directory": "/var/lib/rivet/storage-log",
    "auto_provision_partitions": 1,
    "balancing": { "enabled": false }
  },
  "logs": {}
}
EOF

echo "Creating Service"
cat > /etc/systemd/system/rivet-control.service << 'EOF'
[Unit]
Description=Rivet control plane
After=network-online.target
Wants=network-online.target

[Service]
User=rivet
ExecStart=/usr/local/bin/rivet-engine --config /etc/rivet/config.json
Restart=always
LimitNOFILE=1048576
TimeoutStopSec=660

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now rivet-control.service
echo "Created Service"

cat > /root/setupnode.sh << 'EOLL'
silent() { "$@" >/dev/null 2>&1 || { echo "Error running: $*"; echo "sth error"; exit 1; }; }

VERSION="3.1.7"
LOCAL_IP=$(cat ~/rivit.creds | grep "Rivet ip" | awk '{print $3}')
ADMIN_TOKEN=$(cat ~/rivit.creds | grep "Rivet password" | awk '{print $3}')

read -r -p "Would you like to initialize a node? <y/N> " prompt </dev/tty
if [[ ${prompt,,} =~ ^(y|yes)$ ]]; then

mkdir -p /etc/apt/keyrings
curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_24.x nodistro main" >/etc/apt/sources.list.d/nodesource.list
silent apt-get update
silent apt-get install -y nodejs
npm install -g pnpm

cd /root

mkdir -p rivet-byo-runner
cd rivet-byo-runner
pnpm init
pnpm add rivetkit@${VERSION}
pnpm add open-orange

cat > server.ts << 'EOF'
import http from "node:http";
import path from "node:path";
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import { registry } from "rivetkit";
import { load } from "open-orange/runtime";
import process from "node:process";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const BUNDLE_ROOT = path.join(__dirname, "bundles");
const STATE_FILE = path.join(__dirname, "actor-state.json");
const MGMT_PORT = Number(process.env.MGMT_PORT ?? 9091);

fs.mkdirSync(BUNDLE_ROOT, { recursive: true });

// 状态：name -> { bundlePath, typeName, status: created | running }
let actorState = {};
try {
  const raw = fs.readFileSync(STATE_FILE, "utf8");
  actorState = JSON.parse(raw);
} catch {}

function persistState() {
  fs.writeFileSync(STATE_FILE, JSON.stringify(actorState, null, 2));
}

// 已注册到 rivet 的 type
const registeredTypes = new Set();

// 占位 actor，用来先接入 BYO 节点池
const placeholderActor = {
  async handle() {
    return { ok: false, error: "placeholder" };
  },
};

async function boot() {
  await registry.start({
    actor: placeholderActor,
  });
  console.log("BYO runner attached to rivet control plane");
}

async function loadAndRegister(typeName, bundleDir) {
  if (registeredTypes.has(typeName)) {
    throw new Error(`type ${typeName} already registered`);
  }
  const workerModule = await load(bundleDir);
  registry.registerActor(typeName, workerModule);
  registeredTypes.add(typeName);
  console.log(`registered rivet actor type: ${typeName}`);
}

const mgmtServer = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host}`);
  const method = req.method;

  async function readBody() {
    let buf = "";
    for await (const chunk of req) buf += chunk;
    return buf ? JSON.parse(buf) : {};
  }

  // GET /actors 列表
  if (method === "GET" && url.pathname === "/actors") {
    res.writeHead(200, { "Content-Type": "application/json" });
    return res.end(JSON.stringify(actorState));
  }

  // POST /actor/create
  // body: { name, srcBundlePath, typeName }
  if (method === "POST" && url.pathname === "/actor/create") {
    const body = await readBody();
    const { name, srcBundlePath, typeName } = body;
    if (!name || !srcBundlePath || !typeName) {
      res.writeHead(400);
      return res.end(JSON.stringify({ error: "need name, srcBundlePath, typeName" }));
    }
    if (actorState[name]) {
      res.writeHead(409);
      return res.end(JSON.stringify({ error: "actor name exists" }));
    }
    const destBundle = path.join(BUNDLE_ROOT, name);
    fs.cpSync(srcBundlePath, destBundle, { recursive: true });

    actorState[name] = {
      bundlePath: destBundle,
      typeName,
      status: "created",
    };
    persistState();
    res.writeHead(200, { "Content-Type": "application/json" });
    return res.end(JSON.stringify(actorState[name]));
  }

  // POST /actor/start
  // body: { name }
  if (method === "POST" && url.pathname === "/actor/start") {
    const body = await readBody();
    const { name } = body;
    const rec = actorState[name];
    if (!rec) {
      res.writeHead(404);
      return res.end(JSON.stringify({ error: "actor not found" }));
    }
    if (rec.status === "running") {
      res.writeHead(200);
      return res.end(JSON.stringify(rec));
    }
    await loadAndRegister(rec.typeName, rec.bundlePath);
    rec.status = "running";
    persistState();
    res.writeHead(200, { "Content-Type": "application/json" });
    return res.end(JSON.stringify(rec));
  }

  // POST /actor/unload
  if (method === "POST" && url.pathname === "/actor/unload") {
    const body = await readBody();
    const { name } = body;
    const rec = actorState[name];
    if (!rec) {
      res.writeHead(404);
      return res.end(JSON.stringify({ error: "actor not found" }));
    }
    // 注意：这里只是本地标记，rivet 不支持运行时注销类型
    rec.status = "created";
    persistState();
    res.writeHead(200, { "Content-Type": "application/json" });
    return res.end(JSON.stringify(rec));
  }

  res.writeHead(404);
  res.end(JSON.stringify({ error: "route not found" }));
});

mgmtServer.listen(MGMT_PORT, "127.0.0.1", () => {
  console.log(`API listening on http://127.0.0.1:${MGMT_PORT}`);
});

boot().catch((err) => {
  console.error("boot error", err);
  process.exit(1);
});
EOF

echo "Creating Service"
cat > /etc/systemd/system/rivet-node.service << EOF
[Unit]
Description=Rivet Node
After=network.target

[Service]
Type=simple
WorkingDirectory=/root/rivet-byo-runner
ExecStart=/usr/bin/node server.ts
Restart=on-failure
TimeoutStopSec=60
Environment=RIVET_ENDPOINT=http://default:${ADMIN_TOKEN}@${LOCAL_IP}:6420

[Install]
WantedBy=multi-user.target
EOF
systemctl enable -q --now rivet-node.service
echo "Created Service"
fi

EOLL
chmod +x /root/setupnode.sh

curl http://${LOCAL_IP}:6420/health
curl -X PUT "http://${LOCAL_IP}:6420/pools/default?namespace=default" -H "Authorization: Bearer ${ADMIN_TOKEN}" -H 'Content-Type: application/json' -d '{}'

bash /root/setupnode.sh

curl -H "Authorization: Bearer ${ADMIN_TOKEN}" "http://${LOCAL_IP}:6420/pools/default/nodes?namespace=default"

curl -X POST http://${LOCAL_IP}:9091/load -H "Content-Type: application/json" -d '{ "typeName": "worker_v1", "bundleDir": "/absolute/path/to/out/context" }'
curl http://${LOCAL_IP}:9091/list

echo "Cleaning up"
silent apt-get -y autoremove
silent apt-get -y autoclean
echo "Cleaned"

##############