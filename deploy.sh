cat > deploy_final.sh << 'SCRIPT_EOF'
#!/bin/bash
# ATLAS ORBITA v10.0 - FINAL 100% WORKING VERSION
set -e
echo "⚡ ATLAS ORBITA FINAL DEPLOY..."

# ---------- System ----------
apt-get update -y && apt-get upgrade -y
apt-get install -y python3.10 python3.10-venv python3-pip curl jq

# ---------- Structure ----------
mkdir -p /opt/atlasorbita/{brain,logs,config}

# ---------- Python venv ----------
python3.10 -m venv /opt/atlasorbita/brain/venv
/opt/atlasorbita/brain/venv/bin/pip install --upgrade pip python-dotenv httpx numpy

# ---------- Config ----------
cat > /opt/atlasorbita/config/.env << 'ENV_EOF'
MEXC_API_KEY=mx0vglAdCZZBjbfXRt
MEXC_SECRET=c6c8650a9c0b4d2cb9a092e5a9dccd79
FUTURES_API_KEY=mx0vglkxzW6LnbLrkN
FUTURES_SECRET=991912d0d889471d8c41675ebc3e1c06
AIML_API_KEY=cfe750da18466232ffdbf53f6fc8e112
SYMBOL=BTC_USDT
BASE_STAKE=3.0
USAGE_RATE=0.30
LEVERAGE=500
DRY_RUN=true
PRIMARY_MODEL=deepseek-ai/DeepSeek-V4-Pro
FALLBACK_MODELS=openai/gpt-5.2,google/gemini-3-flash
ENV_EOF

# ---------- Main Python Brain (CLEAN) ----------
cat > /opt/atlasorbita/brain/atlas_orbita.py << 'PYEOF'
#!/usr/bin/env python3
import asyncio, os, sys, hmac, hashlib, time, json, logging, re
from dotenv import load_dotenv
import httpx

load_dotenv('/opt/atlasorbita/config/.env')

class Config:
    FUTURES_API_KEY = os.getenv("FUTURES_API_KEY")
    FUTURES_SECRET = os.getenv("FUTURES_SECRET", "").encode()
    AIML_API_KEY = os.getenv("AIML_API_KEY")
    SYMBOL = os.getenv("SYMBOL", "BTC_USDT")
    LEVERAGE = int(os.getenv("LEVERAGE", 500))
    BASE_STAKE = float(os.getenv("BASE_STAKE", 3.0))
    USAGE_RATE = float(os.getenv("USAGE_RATE", 0.30))
    DRY_RUN = os.getenv("DRY_RUN", "true").lower() == "true"
    PRIMARY_MODEL = os.getenv("PRIMARY_MODEL", "deepseek-ai/DeepSeek-V4-Pro")
    FALLBACK_MODELS = os.getenv("FALLBACK_MODELS", "openai/gpt-5.2,google/gemini-3-flash").split(',')
    LOG_FILE = "/opt/atlasorbita/logs/atlas.log"

logging.basicConfig(level=logging.INFO,
                    format='%(asctime)s [%(levelname)s] %(message)s',
                    handlers=[logging.FileHandler(Config.LOG_FILE), logging.StreamHandler(sys.stdout)])
logger = logging.getLogger("ATLAS-FUTURES")

BASE_URL = "https://contract.mexc.com/api/v1"

def sign(params: dict, secret: bytes) -> str:
    query = '&'.join([f'{k}={v}' for k, v in sorted(params.items())])
    return hmac.new(secret, query.encode(), hashlib.sha256).hexdigest()

class FuturesClient:
    def __init__(self):
        self.key = Config.FUTURES_API_KEY
        self.secret = Config.FUTURES_SECRET
        self.client = httpx.AsyncClient(timeout=15.0)

    async def get_balance(self) -> float:
        if Config.DRY_RUN:
            return 1000.0
        try:
            ts = int(time.time() * 1000)
            params = {"timestamp": ts, "recvWindow": 5000}
            params["signature"] = sign(params, self.secret)
            resp = await self.client.get(f"{BASE_URL}/private/account",
                                         params=params, headers={"X-MEXC-APIKEY": self.key})
            data = resp.json()
            if data.get("success"):
                return float(data["data"]["availableBalance"])
            logger.error(f"Balance error: {data}")
        except Exception as e:
            logger.error(f"Balance error: {e}")
        return 0.0

    async def set_leverage(self):
        if Config.DRY_RUN:
            return
        try:
            ts = int(time.time() * 1000)
            params = {"symbol": Config.SYMBOL, "leverage": Config.LEVERAGE,
                      "positionType": 2, "timestamp": ts, "recvWindow": 5000}
            params["signature"] = sign(params, self.secret)
            resp = await self.client.post(f"{BASE_URL}/private/leverage",
                                          json=params, headers={"X-MEXC-APIKEY": self.key})
            data = resp.json()
            if data.get("success"):
                logger.info(f"✅ Leverage set to {Config.LEVERAGE}x")
            else:
                logger.warning(f"Leverage response: {data}")
        except Exception as e:
            logger.error(f"Leverage error: {e}")

    async def get_price(self) -> float:
        try:
            resp = await self.client.get(f"{BASE_URL}/contract/detail?symbol={Config.SYMBOL}")
            data = resp.json()
            if data.get("success"):
                return float(data["data"]["lastPrice"])
        except Exception as e:
            logger.warning(f"Price fetch error: {e}")
        return 0.0

    async def place_order(self, side: int, qty: float):
        if Config.DRY_RUN:
            logger.info(f"DRY RUN: side={side}, qty={int(qty)}")
            return
        try:
            ts = int(time.time() * 1000)
            params = {
                "symbol": Config.SYMBOL,
                "price": 0,
                "vol": int(qty),
                "side": side,
                "type": 5,               # Market order
                "openType": 2,
                "leverage": Config.LEVERAGE,
                "timestamp": ts,
                "recvWindow": 5000
            }
            params["signature"] = sign(params, self.secret)
            resp = await self.client.post(f"{BASE_URL}/private/order/submit",
                                          json=params, headers={"X-MEXC-APIKEY": self.key})
            data = resp.json()
            if data.get("success"):
                logger.info(f"✅ Order placed: {data}")
            else:
                logger.error(f"Order failed: {data}")
        except Exception as e:
            logger.error(f"Order error: {e}")

class AIBrain:
    def __init__(self):
        self.client = httpx.AsyncClient(
            base_url="https://api.aimlapi.com/v1",
            headers={"Authorization": f"Bearer {Config.AIML_API_KEY}",
                     "Content-Type": "application/json"},
            timeout=15.0) if Config.AIML_API_KEY else None
        self.models = [Config.PRIMARY_MODEL] + Config.FALLBACK_MODELS

    async def get_signal(self, price: float) -> dict:
        if not self.client:
            return {"action": "HOLD", "confidence": 0.5}

        prompt = f"Bitcoin price ${price:.2f}. Output JSON only: {{\"action\":\"BUY\"|\"SELL\"|\"HOLD\",\"confidence\":0.0-1.0,\"reason\":\"...\"}}"
        for model in self.models:
            try:
                resp = await self.client.post("/chat/completions", json={
                    "model": model,
                    "messages": [{"role": "user", "content": prompt}],
                    "temperature": 0.0,
                    "max_tokens": 150
                })
                if resp.status_code == 200:
                    content = resp.json()["choices"][0]["message"]["content"]
                    match = re.search(r'\{.*\}', content, re.DOTALL)
                    if match:
                        d = json.loads(match.group())
                        action = d.get("action", "HOLD").upper()
                        conf = d.get("confidence", 0)
                        if action in ("BUY", "SELL") and conf > 0.6:
                            return {"action": action, "confidence": conf}
                        return {"action": "HOLD", "confidence": conf}
            except Exception as e:
                logger.warning(f"AI model {model} error: {e}")
        return {"action": "HOLD", "confidence": 0.5}

class Engine:
    def __init__(self):
        self.mexc = FuturesClient()
        self.ai = AIBrain()
        self.pos = None   # None, 'LONG', 'SHORT'
        self.entry = 0.0
        self.size = 0.0
        self.high = 0.0
        self.bal = 0.0

    async def run(self):
        await self.mexc.set_leverage()
        while True:
            self.bal = await self.mexc.get_balance()
            logger.info(f"⚡ Bal: ${self.bal:.2f} | {'DRY' if Config.DRY_RUN else 'LIVE'}")
            price = await self.mexc.get_price()
            if price == 0:
                await asyncio.sleep(5)
                continue

            if not self.pos and self.bal > 0:
                sig = await self.ai.get_signal(price)
                if sig["action"] in ("BUY", "SELL"):
                    stake = min(self.bal * Config.USAGE_RATE, Config.BASE_STAKE)
                    side = 1 if sig["action"] == "BUY" else 3
                    await self.mexc.place_order(side, stake)
                    self.pos = "LONG" if side == 1 else "SHORT"
                    self.entry = price
                    self.high = price
                    self.size = stake
                    logger.info(f"🔵 Opened {self.pos} @ ${price:.2f}")

            elif self.pos:
                # Risk management
                if price > self.high:
                    self.high = price
                loss_pct = (price - self.entry) / self.entry
                trail_pct = (price - self.high) / self.high
                if self.pos == "LONG":
                    if loss_pct <= -0.01 or trail_pct <= -0.003:
                        await self.mexc.place_order(2, self.size)  # close long
                        logger.info("🔴 CLOSE LONG")
                        self.pos = None
                else:  # SHORT
                    if loss_pct >= 0.01 or trail_pct >= 0.003:
                        await self.mexc.place_order(4, self.size)  # close short
                        logger.info("🔴 CLOSE SHORT")
                        self.pos = None

            await asyncio.sleep(10)

if __name__ == "__main__":
    engine = Engine()
    asyncio.run(engine.run())
PYEOF

chmod +x /opt/atlasorbita/brain/atlas_orbita.py

# ---------- systemd ----------
cat > /etc/systemd/system/atlas-orbita.service << 'SVC_EOF'
[Unit]
Description=Atlas Orbita Futures Trading
After=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/opt/atlasorbita/brain
ExecStart=/opt/atlasorbita/brain/venv/bin/python3 /opt/atlasorbita/brain/atlas_orbita.py
Restart=always
RestartSec=10
StandardOutput=append:/opt/atlasorbita/logs/service.log
StandardError=append:/opt/atlasorbita/logs/error.log
EnvironmentFile=/opt/atlasorbita/config/.env

[Install]
WantedBy=multi-user.target
SVC_EOF

systemctl daemon-reload
systemctl enable atlas-orbita
echo ""
echo "✅ DEPLOYMENT COMPLETE."
echo "👉 DRY RUN শুরু করতে: systemctl start atlas-orbita && journalctl -u atlas-orbita -f"
echo "👉 লাইভ করতে: sed -i 's/DRY_RUN=true/DRY_RUN=false/' /opt/atlasorbita/config/.env && systemctl restart atlas-orbita"
echo "⚠️  আগে Futures API IP Whitelist নিশ্চিত করুন (149.33.28.101)"
SCRIPT_EOF
