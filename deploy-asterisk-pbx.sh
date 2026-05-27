#!/bin/bash
# =============================================================================
# Asterisk PBX Deployment Script - Caller ID Spoofing Rig
# Target: Debian 12 on AWS EC2 (t3.small, 20GB gp3)
# Trunk: Skyetel (IP auth, CID passthrough)
# =============================================================================
#
# PRE-REQS:
#   1. EC2 instance with Debian 12
#   2. Security Group:
#        - TCP 22       (SSH)         - admin IPs only
#        - UDP 5060     (SIP)         - operator IPs + Skyetel IPs
#        - UDP 10000-20000 (RTP)      - operator IPs + Skyetel IPs
#   3. Skyetel account with:
#        - Funded balance
#        - One US DID purchased
#        - SIP credentials created (phone number routing)
#        - EC2 public IP added to IP group
#   4. Run as root or with sudo
#
# USAGE:
#   chmod +x deploy-asterisk-pbx.sh
#   sudo ./deploy-asterisk-pbx.sh
#
# AFTER RUNNING:
#   1. Edit /etc/asterisk/pjsip.conf:
#      - Fill in Skyetel SIP credentials (username + password)
#      - Set operator passwords (replace all placeholders)
#      - Set your Skyetel DID as the default callerid on each operator
#   2. sudo asterisk -rvvv → pjsip reload
#   3. Register softphones and test
# =============================================================================

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log()  { echo -e "${GREEN}[+]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; exit 1; }

[[ $EUID -ne 0 ]] && err "Run as root (sudo ./deploy-asterisk-pbx.sh)"

# --- Detect EC2 IPs ---
log "Detecting EC2 IPs..."
PUBLIC_IP=$(curl -sf --connect-timeout 5 http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || echo "")
PRIVATE_IP=$(hostname -I | awk '{print $1}')

if [[ -z "$PUBLIC_IP" ]]; then
    warn "Could not detect public IP from EC2 metadata."
    PUBLIC_IP="REPLACE_WITH_YOUR_PUBLIC_IP"
fi

log "Public IP:  $PUBLIC_IP"
log "Private IP: $PRIVATE_IP"

# --- System update & dependencies ---
log "Updating system and installing dependencies..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get upgrade -y -qq
apt-get install -y -qq \
    build-essential \
    wget curl git \
    libncurses5-dev libssl-dev libxml2-dev libsqlite3-dev \
    libedit-dev uuid-dev libjansson-dev \
    pkg-config automake libtool autoconf \
    sox libsox-fmt-all \
    sngrep \
    tcpdump \
    fail2ban \
    iptables-persistent \
    unzip

# --- Install Asterisk 21 LTS ---
ASTERISK_VER="21-current"
log "Downloading Asterisk ${ASTERISK_VER}..."
cd /usr/src
wget -q "https://downloads.asterisk.org/pub/telephony/asterisk/asterisk-${ASTERISK_VER}.tar.gz" \
    -O asterisk.tar.gz
tar xzf asterisk.tar.gz
cd asterisk-21.*/

log "Installing Asterisk prerequisites..."
yes | contrib/scripts/install_prereq install > /dev/null 2>&1 || true

log "Configuring Asterisk build..."
./configure --with-pjproject-bundled --with-jansson-bundled > /dev/null 2>&1

log "Selecting Asterisk modules..."
make menuselect.makeopts
menuselect/menuselect \
    --enable codec_opus \
    --enable CORE-SOUNDS-EN-WAV \
    --enable CORE-SOUNDS-EN-G722 \
    --enable EXTRA-SOUNDS-EN-WAV \
    --enable app_mixmonitor \
    --enable func_callerid \
    --enable res_pjsip \
    --enable res_pjsip_caller_id \
    menuselect.makeopts

log "Building Asterisk (this will take a few minutes)..."
make -j$(nproc) > /dev/null 2>&1
make install > /dev/null 2>&1
make samples > /dev/null 2>&1
make config > /dev/null 2>&1
ldconfig

# --- Create asterisk user ---
log "Creating asterisk system user..."
useradd -r -d /var/lib/asterisk -s /bin/false asterisk 2>/dev/null || true
chown -R asterisk:asterisk /var/lib/asterisk /var/log/asterisk /var/spool/asterisk /var/run/asterisk /etc/asterisk

# =============================================================================
# PJSIP Configuration
# =============================================================================
log "Writing PJSIP configuration..."
cat > /etc/asterisk/pjsip.conf << PJSIP_EOF
; =============================================================================
; PJSIP Configuration - Pentest Vishing PBX
; =============================================================================

; --- Transport ---
[transport-udp]
type=transport
protocol=udp
bind=0.0.0.0:5060
; NAT: EC2 public/private IPs
external_media_address=${PUBLIC_IP}
external_signaling_address=${PUBLIC_IP}
local_net=${PRIVATE_IP}/32
local_net=10.0.0.0/8
local_net=172.16.0.0/12
local_net=192.168.0.0/16

; =============================================================================
; SKYETEL TRUNK
; =============================================================================

[skyetel-auth]
type=auth
auth_type=userpass
username=SKYETEL_USERNAME_HERE
password=SKYETEL_PASSWORD_HERE

[skyetel-endpoint]
type=endpoint
transport=transport-udp
context=from-trunk
disallow=all
allow=ulaw
allow=alaw
outbound_auth=skyetel-auth
aors=skyetel-aor
send_pai=yes
send_rpid=yes
trust_id_outbound=yes

[skyetel-aor]
type=aor
contact=sip:term.skyetel.com

[skyetel-identify]
type=identify
endpoint=skyetel-endpoint
match=term.skyetel.com

; =============================================================================
; SOFTPHONE EXTENSIONS - Register your MicroSIP/Zoiper here
; =============================================================================

[operator1]
type=endpoint
transport=transport-udp
context=vishing-outbound
disallow=all
allow=ulaw
allow=alaw
allow=opus
auth=operator1-auth
aors=operator1
callerid=YOUR_SKYETEL_DID

[operator1-auth]
type=auth
auth_type=userpass
username=operator1
password=CHANGE_ME_OPERATOR1_PASSWORD

[operator1]
type=aor
max_contacts=3
remove_existing=yes

[operator2]
type=endpoint
transport=transport-udp
context=vishing-outbound
disallow=all
allow=ulaw
allow=alaw
allow=opus
auth=operator2-auth
aors=operator2
callerid=YOUR_SKYETEL_DID

[operator2-auth]
type=auth
auth_type=userpass
username=operator2
password=CHANGE_ME_OPERATOR2_PASSWORD

[operator2]
type=aor
max_contacts=3
remove_existing=yes

[operator3]
type=endpoint
transport=transport-udp
context=vishing-outbound
disallow=all
allow=ulaw
allow=alaw
allow=opus
auth=operator3-auth
aors=operator3
callerid=YOUR_SKYETEL_DID

[operator3-auth]
type=auth
auth_type=userpass
username=operator3
password=CHANGE_ME_OPERATOR3_PASSWORD

[operator3]
type=aor
max_contacts=3
remove_existing=yes

[operator4]
type=endpoint
transport=transport-udp
context=vishing-outbound
disallow=all
allow=ulaw
allow=alaw
allow=opus
auth=operator4-auth
aors=operator4
callerid=YOUR_SKYETEL_DID

[operator4-auth]
type=auth
auth_type=userpass
username=operator4
password=CHANGE_ME_OPERATOR4_PASSWORD

[operator4]
type=aor
max_contacts=3
remove_existing=yes
PJSIP_EOF

# =============================================================================
# Dialplan
# =============================================================================
log "Writing dialplan..."
cat > /etc/asterisk/extensions.conf << 'DIALPLAN_EOF'
; =============================================================================
; Dialplan - Pentest Vishing PBX
; =============================================================================

[general]
static=yes
writeprotect=no

; =============================================================================
; OUTBOUND CONTEXT - Softphones dial into this
; =============================================================================
[vishing-outbound]

; --- Standard outbound: 10-digit US dialing ---
exten => _NXXNXXXXXX,1,NoOp(Outbound call to ${EXTEN})
 same => n,ExecIf($["${CALLERID(num)}" = ""]?Set(CALLERID(num)=YOUR_SKYETEL_DID))
 same => n,Set(CDR(userfield)=vishing-engagement)
 same => n,MixMonitor(${STRFTIME(${EPOCH},,%Y%m%d-%H%M%S)}-${CALLERID(num)}-to-${EXTEN}.wav)
 same => n,Dial(PJSIP/${EXTEN}@skyetel-endpoint,60)
 same => n,Hangup()

; --- Short codes (echo test 4443 etc) ---
exten => _XXXX,1,Dial(PJSIP/${EXTEN}@skyetel-endpoint,60)

; =============================================================================
; INBOUND from trunk (callback scenarios)
; =============================================================================
[from-trunk]
exten => _X.,1,NoOp(Inbound call from ${CALLERID(num)})
 same => n,Answer()
 same => n,MixMonitor(${STRFTIME(${EPOCH},,%Y%m%d-%H%M%S)}-inbound-${CALLERID(num)}.wav)
 same => n,Dial(PJSIP/operator1&PJSIP/operator2&PJSIP/operator3&PJSIP/operator4,30)
 same => n,Hangup()

; --- Set CID subroutine ---
[set-cid]
exten => s,1,NoOp(Preserving caller ID: ${CALLERID(all)})
 same => n,Return()
DIALPLAN_EOF

# =============================================================================
# Asterisk core config
# =============================================================================
log "Tuning asterisk.conf..."
cat > /etc/asterisk/asterisk.conf << 'AST_CONF'
[directories](!)
astetcdir => /etc/asterisk
astmoddir => /usr/lib/asterisk/modules
astvarlibdir => /var/lib/asterisk
astdbdir => /var/lib/asterisk
astkeydir => /var/lib/asterisk
astdatadir => /var/lib/asterisk
astagidir => /var/lib/asterisk/agi-bin
astspooldir => /var/spool/asterisk
astrundir => /var/run/asterisk
astlogdir => /var/log/asterisk
astsbindir => /usr/sbin

[options]
runuser = asterisk
rungroup = asterisk
documentation_language = en_US
AST_CONF

log "Configuring modules..."
cat > /etc/asterisk/modules.conf << 'MOD_CONF'
[modules]
autoload=yes
noload=chan_sip.so
noload=res_hep.so
noload=res_hep_pjsip.so
noload=res_hep_rtcp.so
MOD_CONF

# --- Recording directory ---
log "Setting up recording directory..."
mkdir -p /var/spool/asterisk/monitor
chown asterisk:asterisk /var/spool/asterisk/monitor

# --- fail2ban ---
log "Configuring fail2ban for SIP protection..."
cat > /etc/fail2ban/jail.d/asterisk.conf << 'F2B_CONF'
[asterisk]
enabled = true
port = 5060
filter = asterisk
logpath = /var/log/asterisk/messages
maxretry = 3
findtime = 600
bantime = 3600
F2B_CONF

systemctl enable fail2ban
systemctl restart fail2ban

# =============================================================================
# Spoof script
# =============================================================================
log "Installing spoof.sh..."
cat > /home/admin/spoof.sh << 'SPOOF_EOF'
#!/bin/bash
# Usage: ./spoof.sh <operator_number> <spoof_number>
# Example: ./spoof.sh 1 2125551234

set -euo pipefail

PJSIP_CONF="/etc/asterisk/pjsip.conf"

if [ $# -ne 2 ]; then
    echo "Usage: ./spoof.sh <operator_number> <spoof_number>"
    echo "  Example: ./spoof.sh 1 2125551234"
    exit 1
fi

OPERATOR="$1"
SPOOF="$2"

if [[ ! "$OPERATOR" =~ ^[1-4]$ ]]; then
    echo "[!] Invalid operator. Use 1, 2, 3, or 4."
    exit 1
fi

if [[ ! "$SPOOF" =~ ^[2-9][0-9]{2}[2-9][0-9]{5}$ ]]; then
    echo "[!] Invalid number: ${SPOOF}"
    echo "    Must be 10 digits, valid US format (NXX-NXX-XXXX)"
    exit 1
fi

SECTION="operator${OPERATOR}"

sudo sed -i "/^\[${SECTION}\]$/,/^\[/{s/^callerid=.*/callerid=${SPOOF}/}" "$PJSIP_CONF"
sudo asterisk -rx "pjsip reload" > /dev/null 2>&1

CURRENT=$(grep -A 15 "^\[${SECTION}\]" "$PJSIP_CONF" | grep "^callerid=" | head -1 | cut -d= -f2)
echo "[+] Operator ${OPERATOR} caller ID set to: ${CURRENT}"
SPOOF_EOF
chmod +x /home/admin/spoof.sh

# --- Enable and start Asterisk ---
log "Starting Asterisk..."
systemctl enable asterisk
systemctl restart asterisk

# =============================================================================
# Summary
# =============================================================================
echo ""
echo "============================================================================="
echo -e "${GREEN} Vishing PBX Deployment Complete${NC}"
echo "============================================================================="
echo ""
echo "  EC2 Public IP:   $PUBLIC_IP"
echo "  EC2 Private IP:  $PRIVATE_IP"
echo ""
echo "  BEFORE MAKING CALLS, edit /etc/asterisk/pjsip.conf:"
echo "    1. Set Skyetel credentials (SKYETEL_USERNAME_HERE / SKYETEL_PASSWORD_HERE)"
echo "    2. Set operator passwords (CHANGE_ME_OPERATOR*_PASSWORD)"
echo "    3. Replace YOUR_SKYETEL_DID with your Skyetel DID (10 digits)"
echo "    4. pjsip reload"
echo ""
echo "  Also replace YOUR_SKYETEL_DID in /etc/asterisk/extensions.conf:"
echo "    1. dialplan reload"
echo ""
echo "  Spoofing:"
echo "    ./spoof.sh 1 2125551234    # Set operator1 CID"
echo "    Then dial target from MicroSIP normally"
echo ""
echo "  Recordings: /var/spool/asterisk/monitor/"
echo "  SIP debug:  sudo sngrep"
echo "  CLI:        sudo asterisk -rvvv"
echo "============================================================================="
