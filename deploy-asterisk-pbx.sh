#!/bin/bash
# =============================================================================
# Asterisk PBX Deployment Script - Pentest Vishing Setup
# Target: Debian 12 / Ubuntu 24.04 on AWS EC2 (t3.small recommended)
# =============================================================================
# 
# PRE-REQS:
#   1. EC2 instance with Debian 12 or Ubuntu 24.04
#   2. Elastic IP attached
#   3. Security Group:
#        - TCP 22 (SSH) - your IP only
#        - UDP 5060 (SIP) - trunk provider IP(s) + your IP
#        - UDP 10000-20000 (RTP) - trunk provider IP(s) + your IP
#        - TCP 5061 (SIP TLS, optional) - trunk provider IP(s)
#   4. Run as root or with sudo
#
# USAGE:
#   chmod +x deploy-asterisk-pbx.sh
#   sudo ./deploy-asterisk-pbx.sh
#
# After running, configure your SIP trunk creds in:
#   /etc/asterisk/pjsip.conf
#   /etc/asterisk/extensions.conf
# =============================================================================

set -euo pipefail

# --- Color output ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log()  { echo -e "${GREEN}[+]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err()  { echo -e "${RED}[✗]${NC} $1"; exit 1; }

# --- Sanity checks ---
[[ $EUID -ne 0 ]] && err "Run as root (sudo ./deploy-asterisk-pbx.sh)"

# --- Detect public IP (EC2 metadata) ---
log "Detecting EC2 public IP..."
PUBLIC_IP=$(curl -sf --connect-timeout 5 http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || echo "")
PRIVATE_IP=$(hostname -I | awk '{print $1}')

if [[ -z "$PUBLIC_IP" ]]; then
    warn "Could not detect public IP from EC2 metadata."
    warn "If you're behind a NAT, set PUBLIC_IP manually in pjsip.conf later."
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

log "Selecting Asterisk modules (this takes a minute)..."
make menuselect.makeopts
# Enable opus codec, recording, and sounds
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

# --- PJSIP Configuration ---
log "Writing PJSIP configuration..."
cat > /etc/asterisk/pjsip.conf << 'PJSIP_EOF'
; =============================================================================
; PJSIP Configuration - Pentest Vishing PBX
; =============================================================================

; --- Transport ---
[transport-udp]
type=transport
protocol=udp
bind=0.0.0.0:5060
; NAT: Set these to your EC2 IPs
external_media_address=EXTERNAL_IP_PLACEHOLDER
external_signaling_address=EXTERNAL_IP_PLACEHOLDER
local_net=PRIVATE_IP_PLACEHOLDER/32
local_net=10.0.0.0/8
local_net=172.16.0.0/12
local_net=192.168.0.0/16

; =============================================================================
; SIP TRUNK - Update with your provider's details
; =============================================================================
; Example below is for VoIP.ms - adjust for your provider
;
; [voipms]
; type=registration
; transport=transport-udp
; outbound_auth=voipms-auth
; server_uri=sip:YOUR_SERVER.voip.ms
; client_uri=sip:YOUR_ACCOUNT@YOUR_SERVER.voip.ms
; retry_interval=60
;
; [voipms-auth]
; type=auth
; auth_type=userpass
; username=YOUR_ACCOUNT
; password=YOUR_PASSWORD
;
; [voipms-endpoint]
; type=endpoint
; transport=transport-udp
; context=from-trunk
; disallow=all
; allow=ulaw
; allow=alaw
; outbound_auth=voipms-auth
; aors=voipms-aor
; from_user=YOUR_ACCOUNT
; send_pai=yes
; send_rpid=yes
; trust_id_outbound=yes
;
; [voipms-aor]
; type=aor
; contact=sip:YOUR_SERVER.voip.ms
;
; [voipms-identify]
; type=identify
; endpoint=voipms-endpoint
; match=YOUR_SERVER.voip.ms

; =============================================================================
; SOFTPHONE EXTENSIONS - Register your Zoiper/MicroSIP here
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
aors=operator1-aor
callerid="Operator 1" <5551234567>

[operator1-auth]
type=auth
auth_type=userpass
username=operator1
password=CHANGE_ME_STRONG_PASSWORD_1

[operator1-aor]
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
aors=operator2-aor
callerid="Operator 2" <5551234567>

[operator2-auth]
type=auth
auth_type=userpass
username=operator2
password=CHANGE_ME_STRONG_PASSWORD_2

[operator2-aor]
type=aor
max_contacts=3
remove_existing=yes

PJSIP_EOF

# Replace IP placeholders
sed -i "s/EXTERNAL_IP_PLACEHOLDER/${PUBLIC_IP}/g" /etc/asterisk/pjsip.conf
sed -i "s/PRIVATE_IP_PLACEHOLDER/${PRIVATE_IP}/g" /etc/asterisk/pjsip.conf

# --- Dialplan ---
log "Writing dialplan (extensions.conf)..."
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

; --- Standard outbound: Dials with the caller ID set on the endpoint ---
; Dial 1 + 10-digit number
exten => _1NXXNXXXXXX,1,NoOp(Outbound call to ${EXTEN})
 same => n,Set(CDR(userfield)=vishing-engagement)
 same => n,MixMonitor(${STRFTIME(${EPOCH},,%Y%m%d-%H%M%S)}-${CALLERID(num)}-to-${EXTEN}.wav)
 same => n,Dial(PJSIP/${EXTEN}@voipms-endpoint,60,b(set-cid^s^1))
 same => n,Hangup()

; 10-digit dialing (auto-prepend 1)
exten => _NXXNXXXXXX,1,Goto(vishing-outbound,1${EXTEN},1)

; =============================================================================
; SPOOF CONTEXT - Dial *SPOOFNUM*DESTNUM to set arbitrary caller ID
; =============================================================================
; Example: *2125551234*8005551234 spoofs 212-555-1234 calling 800-555-1234
;
[vishing-outbound]
exten => _*NXXNXXXXXX*NXXNXXXXXX,1,NoOp(Spoofed call)
 same => n,Set(SPOOF_CID=${FILTER(0-9,${CUT(EXTEN,*,1)})})
 same => n,Set(DEST=${FILTER(0-9,${CUT(EXTEN,*,2)})})
 same => n,Set(CALLERID(num)=${SPOOF_CID})
 same => n,Set(CALLERID(name)=${SPOOF_CID})
 same => n,Set(CDR(userfield)=vishing-spoof)
 same => n,MixMonitor(${STRFTIME(${EPOCH},,%Y%m%d-%H%M%S)}-spoof-${SPOOF_CID}-to-${DEST}.wav)
 same => n,Dial(PJSIP/1${DEST}@voipms-endpoint,60)
 same => n,Hangup()

; --- Spoof with custom CNAM ---
; Dial **CNAM*SPOOFNUM*DESTNUM  
; Example: **IT Support*2125551234*8005551234
exten => _**X.*NXXNXXXXXX*NXXNXXXXXX,1,NoOp(Spoofed call with custom CNAM)
 same => n,Set(SPOOF_NAME=${CUT(EXTEN,*,2)})
 same => n,Set(SPOOF_CID=${FILTER(0-9,${CUT(EXTEN,*,3)})})
 same => n,Set(DEST=${FILTER(0-9,${CUT(EXTEN,*,4)})})
 same => n,Set(CALLERID(num)=${SPOOF_CID})
 same => n,Set(CALLERID(name)=${SPOOF_NAME})
 same => n,Set(CDR(userfield)=vishing-spoof-cnam)
 same => n,MixMonitor(${STRFTIME(${EPOCH},,%Y%m%d-%H%M%S)}-spoof-${SPOOF_CID}-to-${DEST}.wav)
 same => n,Dial(PJSIP/1${DEST}@voipms-endpoint,60)
 same => n,Hangup()

; =============================================================================
; INBOUND from trunk (if needed for callback scenarios)
; =============================================================================
[from-trunk]
exten => _X.,1,NoOp(Inbound call from ${CALLERID(num)})
 same => n,Answer()
 same => n,MixMonitor(${STRFTIME(${EPOCH},,%Y%m%d-%H%M%S)}-inbound-${CALLERID(num)}.wav)
 same => n,Dial(PJSIP/operator1&PJSIP/operator2,30)
 same => n,Voicemail(100@default,u)
 same => n,Hangup()

; --- Set CID subroutine (used by b() option in Dial) ---
[set-cid]
exten => s,1,NoOp(Preserving caller ID: ${CALLERID(all)})
 same => n,Return()

DIALPLAN_EOF

# --- Asterisk general config tweaks ---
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

# --- Modules config - load only what we need ---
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

# --- Basic fail2ban for SIP ---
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

# --- Enable and start Asterisk ---
log "Starting Asterisk..."
systemctl enable asterisk
systemctl restart asterisk

# --- Summary ---
echo ""
echo "============================================================================="
echo -e "${GREEN} Asterisk PBX Deployment Complete${NC}"
echo "============================================================================="
echo ""
echo "  Public IP:   $PUBLIC_IP"
echo "  Private IP:  $PRIVATE_IP"
echo ""
echo "  Softphone Credentials:"
echo "    Extension 1:  operator1 / CHANGE_ME_STRONG_PASSWORD_1"
echo "    Extension 2:  operator2 / CHANGE_ME_STRONG_PASSWORD_2"
echo ""
echo "  Config Files:"
echo "    /etc/asterisk/pjsip.conf       <- SIP trunk + extensions"
echo "    /etc/asterisk/extensions.conf   <- Dialplan"
echo ""
echo "  Recordings:  /var/spool/asterisk/monitor/"
echo ""
echo "  Dialing Patterns:"
echo "    Normal:     1NXXNXXXXXX  or  NXXNXXXXXX"
echo "    Spoof CID:  *SPOOFNUM*DESTNUM"
echo "    Spoof+Name: **CNAM*SPOOFNUM*DESTNUM"
echo ""
echo "  NEXT STEPS:"
echo "    1. Edit /etc/asterisk/pjsip.conf - uncomment & fill in trunk creds"
echo "    2. Change softphone passwords!"
echo "    3. asterisk -rvvv  (connect to CLI)"
echo "    4. pjsip reload    (after editing pjsip.conf)"
echo "    5. dialplan reload (after editing extensions.conf)"
echo ""
echo "  USEFUL CLI COMMANDS:"
echo "    pjsip show endpoints        - verify extensions registered"
echo "    pjsip show registrations     - verify trunk registration"
echo "    core show channels           - active calls"
echo "    core set verbose 5           - crank up debug output"
echo ""
echo "  SIP DEBUG:  sngrep  (run from shell to watch SIP traffic live)"
echo "============================================================================="
