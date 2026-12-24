#!/bin/bash

# ===============================
# COMP_MANIYA FULL KASKAD PRO
# Telegram: https://t.me/computerchik
# YouTube: https://www.youtube.com/@comp_maniya
# ===============================
# ВЕРСИЯ: 3.0
# ДАТА РЕЛИЗА: 2 ноября 2026
# СТАТУС: Beta Testing ⚠️
# GIT COMMIT: [будет добавлен автоматически]
# ===============================
# Релиз beta: изменения firewall/restore требуют проверки на staging
# Перед production применением сделайте независимый аудит и проверенную резервную копию
# Автоматическая миграция при первом запуске
# ===============================
# BREAKING CHANGES:
# - Новый формат метаданных правил (добавлен UUID)
# - SNAT должен ограничиваться идентификатором потока перенаправления
# - Backup/restore переработан (iptables-restore compatible)
# ===============================

# --- НОРМАЛИЗАЦИЯ ОКОНЧАНИЙ СТРОК ---
if file "$0" 2>/dev/null | grep -q "CRLF"; then
    sed -i 's/\r$//' "$0"
    chmod +x "$0"
fi

# --- ЦВЕТА ---
RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
MAGENTA='\033[0;35m'
WHITE='\033[1;37m'
BLUE='\033[0;34m'
NC='\033[0m'

# --- КОНСТАНТЫ И ПЕРЕМЕННЫЕ СОСТОЯНИЯ ---
CM_VERSION="3.0"
CM_RULES_FILE="/root/.comp_maniya_rules"
CM_STATE_DIR="/var/lib/comp_maniya"
CM_SYSCTL_FILE="/etc/sysctl.d/90-comp-maniya.conf"
BACKUP_DIR="/root"

# --- СИСТЕМА ЛОГИРОВАНИЯ ---

LOG_FILE="/var/log/comp_maniya/comp_maniya.log"
LOG_LEVEL="${CM_LOG_LEVEL:-INFO}"

init_logging() {
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
    touch "$LOG_FILE" 2>/dev/null || LOG_FILE="/tmp/comp_maniya.log"
}

log_message() {
    local level=$1; shift
    local message="$*"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$timestamp] [$level] $message" | tee -a "$LOG_FILE"
}

log_debug() { [[ "$LOG_LEVEL" == "DEBUG" ]] && log_message "DEBUG" "$@"; }
log_info() { log_message "INFO" "$@"; }
log_warn() { log_message "WARN" "$@" >&2; }
log_error() { log_message "ERROR" "$@" >&2; }
log_success() { log_message "SUCCESS" "$@"; }

# --- ВСПОМОГАТЕЛЬНЫЕ ФУНКЦИИ ---

type_text() {
    local text="$1"
    local delay=0.03
    for (( i=0; i<${#text}; i++ )); do
        echo -n "${text:$i:1}"
        sleep $delay
    done
    echo ""
}

check_root() {
    if [ "$EUID" -ne 0 ]; then
        echo -e "${RED}[ERROR] Запустите скрипт с правами root!${NC}"
        exit 1
    fi
}

# --- ФУНКЦИИ ВАЛИДАЦИИ ---

validate_ipv4() {
    local ip=$1
    if [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        local IFS=.
        local -a octets=($ip)
        for octet in "${octets[@]}"; do
            if (( octet > 255 )); then
                return 1
            fi
        done
        return 0
    fi
    return 1
}

validate_ipv6() {
    local ip=$1
    [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || return 1
    
    # Попытка использовать Python для точной валидации
    if command -v python3 &>/dev/null; then
        if python3 -c 'import ipaddress, sys; ipaddress.IPv6Address(sys.argv[1])' "$ip" 2>/dev/null; then
            return 0
        else
            return 1
        fi
    fi
    
    # Fallback: улучшенная regex
    # Полный IPv6: 8 групп по 4 hex цифры
    if [[ $ip =~ ^([0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}$ ]]; then
        return 0
    fi
    
    # Compressed форма с ::
    if [[ $ip =~ ^(([0-9a-fA-F]{1,4}:)*)::(([0-9a-fA-F]{1,4}:)*[0-9a-fA-F]{1,4})?$ ]]; then
        return 0
    fi
    
    # Loopback ::1
    if [[ $ip == "::1" ]]; then
        return 0
    fi
    
    # Any ::
    if [[ $ip == "::" ]]; then
        return 0
    fi
    
    return 1
}

validate_port() {
    local port=$1
    if [[ $port =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ]; then
        return 0
    fi
    return 1
}

get_ip_type() {
    local ip=$1
    if validate_ipv4 "$ip"; then
        echo "ipv4"
    elif validate_ipv6 "$ip"; then
        echo "ipv6"
    else
        echo "invalid"
    fi
}

# --- UUID GENERATION ---

generate_uuid() {
    if command -v uuidgen &>/dev/null; then
        uuidgen | tr '[:upper:]' '[:lower:]'
    else
        # Fallback: pseudo-UUID
        echo "$(date +%s)-$$-$RANDOM"
    fi
}

# --- METADATA V3 ---

save_rule_metadata_v3() {
    local proto=$1 in_port=$2 out_port=$3 target_ip=$4 name=$5 uuid=$6 destination=${7:-$CM_RULES_FILE}
    local timestamp=$(date +%s)
    
    echo "${proto}|${in_port}|${out_port}|${target_ip}|${name}|${timestamp}|${uuid}" >> "$destination"
}

# --- SSH ПОРТИРОВАНИЕ (3-УРОВНЕВАЯ ПРОВЕРКА) ---

get_ssh_ports() {
    local -a ssh_ports=()
    
    # Метод 1: Эффективная конфигурация sshd
    if command -v sshd &> /dev/null; then
        local ports_from_config=$(sshd -T 2>/dev/null | grep "^port " | awk '{print $2}')
        while IFS= read -r port; do
            [[ -n "$port" ]] && ssh_ports+=("$port")
        done <<< "$ports_from_config"
    fi
    
    # Метод 2: Фактически слушающие порты (ss)
    if command -v ss &> /dev/null; then
        local ports_from_ss=$(ss -lntp 2>/dev/null | grep sshd | grep -oP ':\K\d+(?=/sshd)' | sort -u)
        while IFS= read -r port; do
            [[ -n "$port" ]] && ssh_ports+=("$port")
        done <<< "$ports_from_ss"
    fi
    
    # Метод 3: Конфиг файл как fallback
    if [ ${#ssh_ports[@]} -eq 0 ]; then
        local ports_from_file=$(grep -rE "^Port " /etc/ssh/ 2>/dev/null | awk '{print $2}')
        while IFS= read -r port; do
            [[ -n "$port" ]] && ssh_ports+=("$port")
        done <<< "$ports_from_file"
    fi
    
    # Финальный fallback
    if [ ${#ssh_ports[@]} -eq 0 ]; then
        ssh_ports=(22)
    fi
    
    # Вернуть уникальные порты
    printf '%s\n' "${ssh_ports[@]}" | sort -u | tr '\n' ' '
}

check_ssh_port_conflict() {
    local test_port=$1
    local ssh_ports=($(get_ssh_ports))
    
    for ssh_port in "${ssh_ports[@]}"; do
        if [[ "$test_port" == "$ssh_port" ]]; then
            return 0  # Конфликт найден
        fi
    done
    return 1  # Конфликта нет
}

# --- ПРОВЕРКА ДОСТУПНОСТИ ПОРТОВ ---

check_port_available_local() {
    local port=$1 proto=$2
    
    if [[ "$proto" == "tcp" ]]; then
        # Проверка TCP
        if ss -H -lnt 2>/dev/null | awk '{print $4}' | grep -q ":${port}$"; then
            return 1  # Порт занят
        fi
    elif [[ "$proto" == "udp" ]]; then
        # Проверка UDP
        if ss -H -lnu 2>/dev/null | awk '{print $4}' | grep -q ":${port}$"; then
            return 1  # Порт занят
        fi
    else
        log_error "Неизвестный протокол: $proto"
        return 1
    fi
    
    return 0  # Порт свободен
}

check_rule_port_conflict() {
    local port=$1

    # Проверяем только фактически созданные COMP_MANIYA правила.
    if iptables -t nat -S CM_DNAT_RULES 2>/dev/null | \
        grep -Eq -- "(^|[[:space:]])--dport[[:space:]]+$port([[:space:]]|$)"; then
        return 0
    fi

    for svc_file in /etc/systemd/system/socat-ipv6-*.service; do
        [[ -f "$svc_file" ]] || continue
        if [[ "$(basename "$svc_file")" =~ ^socat-ipv6-${port}-(tcp|udp)\.service$ ]]; then
            return 0
        fi
    done

    return 1
}

check_tcp_port_reachable() {
    local ip=$1 port=$2
    
    if ! validate_ipv4 "$ip" && ! validate_ipv6 "$ip"; then
        return 1
    fi
    
    # Для IPv4 используем /dev/tcp
    if validate_ipv4 "$ip"; then
        timeout 5 bash -c "</dev/tcp/$ip/$port" 2>/dev/null
        return $?
    fi
    
    # Для IPv6 используем nc или curl
    if validate_ipv6 "$ip"; then
        if command -v nc &>/dev/null; then
            timeout 5 nc -z -w 3 "$ip" "$port" 2>/dev/null
            return $?
        elif command -v curl &>/dev/null; then
            timeout 5 curl -s "http://[$ip]:$port" -o /dev/null 2>/dev/null
            local ret=$?
            # curl возвращает 7 если не может подключиться, 0 или 52 если подключился
            [[ $ret -eq 0 || $ret -eq 52 ]] && return 0
            return 1
        else
            log_warn "nc/curl не установлен, пропускаю проверку IPv6"
            return 0
        fi
    fi
    
    return 1
}

check_udp_port_reachable() {
    local ip=$1 port=$2
    
    if ! validate_ipv4 "$ip" && ! validate_ipv6 "$ip"; then
        return 1
    fi
    
    # UDP проверка через netcat
    if command -v nc &> /dev/null; then
        timeout 3 nc -zu "$ip" "$port" 2>/dev/null
        return $?
    fi
    
    return 0  # Если nc нет, пропускаем
}

# --- MASQUERADE MANAGEMENT (v3.0 FIX) ---

ensure_masquerade_for_interface() {
    local iface=$1 target_ip=$2 proto=$3 in_port=$4 out_port=$5 marker=$6
    [[ -n "$iface" && -n "$target_ip" && -n "$proto" && -n "$in_port" && -n "$out_port" && -n "$marker" ]] || return 1
    if [[ ! "$iface" =~ ^[a-zA-Z0-9_.:@-]+$ || "$marker" == *\'* || "$marker" == *\"* ]]; then return 1; fi

    # NAT hook может видеть исходные исходящие соединения; conntrack ограничивает DNAT-поток по original destination port.
    if iptables -t nat -C CM_SNAT_RULES -p "$proto" -d "$target_ip" -o "$iface" \
        --dport "$out_port" -m conntrack --ctstate DNAT --ctorigdstport "$in_port" \
        -m comment --comment "$marker:masq" -j MASQUERADE 2>/dev/null; then
        return 0
    fi
    # Firewall fallback: if conntrack match modules are unavailable, abort explicitly rather than installing broad SNAT.
    if ! iptables -t nat -C CM_SNAT_RULES -p "$proto" -d "$target_ip" -o "$iface" \
        --dport "$out_port" -m conntrack --ctstate DNAT --ctorigdstport "$in_port" \
        -m comment --comment "$marker:masq" -j MASQUERADE 2>/dev/null; then
        if ! iptables -t nat -A CM_SNAT_RULES -p "$proto" -d "$target_ip" -o "$iface" \
            --dport "$out_port" -m conntrack --ctstate DNAT --ctorigdstport "$in_port" \
            -m comment --comment "$marker:masq" -j MASQUERADE; then
            log_error "Не удалось добавить точное SNAT правило (conntrack DNAT match недоступен)"
            return 1
        fi
    fi
    return 0
}

# --- УПРАВЛЕНИЕ IPTABLES ЦЕПОЧКАМИ (БЕЗОПАСНОСТЬ) ---

ensure_cm_chains() {
    log_debug "Проверка CM_* цепочек..."
    
    local chains=(
        "filter:CM_INPUT"
        "filter:CM_FORWARD"
        "nat:CM_DNAT_RULES"
        "nat:CM_SNAT_RULES"
    )
    
    local jumps=(
        "filter:INPUT:CM_INPUT"
        "filter:FORWARD:CM_FORWARD"
        "nat:PREROUTING:CM_DNAT_RULES"
        "nat:POSTROUTING:CM_SNAT_RULES"
    )
    
    # Создание цепочек (если не существуют)
    for entry in "${chains[@]}"; do
        IFS=':' read -r table chain <<< "$entry"
        
        if ! iptables -t "$table" -L "$chain" -n >/dev/null 2>&1; then
            log_info "Создание цепочки: $table/$chain"
            if ! iptables -t "$table" -N "$chain"; then
                log_error "Ошибка создания цепочки $chain"
                return 1
            fi
        fi
    done
    
    # Создание переходов (если не существуют)
    for entry in "${jumps[@]}"; do
        IFS=':' read -r table parent child <<< "$entry"
        
        local jump_marker="COMP_MANIYA:v3:jump:$child"
        # Проверяем точный собственный переход (включая comment marker).
        if iptables -t "$table" -C "$parent" -m comment --comment "$jump_marker" -j "$child" 2>/dev/null; then
            log_debug "Переход $parent → $child уже существует"
            continue
        fi
        
        log_info "Добавление перехода: $table/$parent → $child"
        
        # Определяем позицию вставки
        # Вставляем ПЕРЕД последним правилом (обычно default policy)
        local total_rules=$(iptables -t "$table" -L "$parent" --line-numbers -n 2>/dev/null | \
            tail -n +3 | wc -l)
        
        if [[ $total_rules -gt 0 ]]; then
            # Вставляем перед последним правилом
            if ! iptables -t "$table" -I "$parent" "$total_rules" -m comment --comment "$jump_marker" -j "$child"; then
                log_error "Ошибка добавления перехода $parent → $child"
                return 1
            fi
        else
            # Если правил нет, просто добавляем в конец
            if ! iptables -t "$table" -A "$parent" -m comment --comment "$jump_marker" -j "$child"; then
                log_error "Ошибка добавления перехода $parent → $child"
                return 1
            fi
        fi
    done
    
    log_success "CM_* цепочки готовы"
    return 0
}

# Сохранение информации о правиле для миграции
save_rule_metadata() {
    local proto=$1 in_port=$2 out_port=$3 target_ip=$4 name=$5
    
    echo "${proto}|${in_port}|${out_port}|${target_ip}|${name}|$(date +%s)" >> "$CM_RULES_FILE"
}

# --- ПОДГОТОВКА СИСТЕМЫ ---

prepare_system() {
    echo -e "${YELLOW}[*] Подготовка системы...${NC}"
    
    # Создание каталогов и логирования только после проверки root.
    mkdir -p "$CM_STATE_DIR" 2>/dev/null || return 1
    init_logging

    # Определение реальных SSH портов
    SSH_PORTS=($(get_ssh_ports))
    export SSH_PORTS
    echo -e "${CYAN}[OK] SSH порты определены: ${SSH_PORTS[*]}${NC}"
    
    # Автоматическое создание глобальной команды compmaniya
    if [ "$0" != "/usr/local/bin/compmaniya" ]; then
        cp -f "$0" "/usr/local/bin/compmaniya"
        chmod +x "/usr/local/bin/compmaniya"
        echo -e "${CYAN}[OK] Команда compmaniya установлена${NC}"
    fi

    # Изолированная настройка sysctl; сохраняем прежние значения для uninstall.
    if [[ ! -f "$CM_STATE_DIR/sysctl.previous" ]]; then
        local old_forward old_qdisc old_congestion
        old_forward=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0)
        old_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo fq_codel)
        old_congestion=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo cubic)
        printf '%s|%s|%s\n' "$old_forward" "$old_qdisc" "$old_congestion" > "$CM_STATE_DIR/sysctl.previous"
    fi
    cat > "$CM_SYSCTL_FILE" <<'EOF'
net.ipv4.ip_forward=1
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
    sysctl -p "$CM_SYSCTL_FILE" >/dev/null 2>&1 || log_warn "Не удалось применить некоторые sysctl параметры"

    # Установка зависимостей
    export DEBIAN_FRONTEND=noninteractive
    if ! dpkg -s iptables-persistent >/dev/null 2>&1 || ! command -v socat >/dev/null 2>&1; then
        echo -e "${YELLOW}[*] Установка зависимостей (может занять время)...${NC}"
        apt-get update -y > /dev/null 2>&1
        if ! apt-get install -y iptables-persistent netfilter-persistent qrencode socat netcat-openbsd 2>/dev/null; then
            echo -e "${RED}[WARNING] Ошибка при установке зависимостей. Некоторые функции могут не работать.${NC}"
        fi
    fi
    
    # Создание CM цепочек и миграция только при успешной подготовке.
    ensure_cm_chains || { log_error "Не удалось создать firewall цепочки"; return 1; }
    migrate_legacy_rules || { log_error "Миграция не завершена; остановлено дальнейшее применение изменений"; return 1; }
    echo -e "${GREEN}[OK] Система готова${NC}"
}

# --- МИГРАЦИЯ СТАРЫХ ПРАВИЛ (v3.0 БЕЗОПАСНАЯ) ---

migrate_v2_to_v3() {
    local v2_marker="/root/.compmaniya_v1_migrated"
    local v3_marker="$CM_STATE_DIR/migrated_to_v3"
    
    # Проверка: уже мигрировано на v3
    [[ -f "$v3_marker" ]] && {
        log_debug "Миграция v3 уже выполнена"
        return 0
    }
    
    # Проверка: есть ли v2.0-safe установка
    if [[ ! -f "$v2_marker" ]] || [[ ! -f "$CM_RULES_FILE" ]]; then
        log_info "Чистая установка v3.0"
        touch "$v3_marker"
        return 0
    fi
    
    log_info "═══════════════════════════════════════════════"
    log_info "  Обнаружена установка v2.0-safe"
    log_info "  Начинается миграция на v3.0..."
    log_info "═══════════════════════════════════════════════"
    
    # Создание safety backup
    log_info "Создание backup перед миграцией..."
    local backup_name="pre-v3-migration-$(date +%Y%m%d-%H%M%S)"
    if ! backup_rules_v3 "$backup_name"; then
        log_error "Не удалось создать backup. Миграция прервана."
        return 1
    fi
    
    # Счётчик мигрированных правил
    local migrated_count=0
    local failed_count=0
    local legacy_rules_file="$CM_RULES_FILE"
    local migrated_rules_file="$CM_STATE_DIR/rules.v3.tmp"
    : > "$migrated_rules_file"
    declare -A seen_legacy=()
    
    # Миграция через МЕТАДАННЫЕ (не парсинг iptables!)
    log_info "Миграция правил из метаданных..."
    while IFS='|' read -r proto in_port out_port target_ip name timestamp; do
        [[ -z "$proto" ]] && continue
        
        log_info "Обработка: $proto $in_port → $target_ip:$out_port"
        local legacy_key="$proto|$in_port|$out_port|$target_ip"
        [[ -n "${seen_legacy[$legacy_key]:-}" ]] && continue
        seen_legacy[$legacy_key]=1
        
        # Проверка существования правила в CM_DNAT_RULES
        if [[ "$proto" != "tcp" && "$proto" != "udp" ]] || ! validate_port "$in_port" || ! validate_port "$out_port" || ! validate_ipv4 "$target_ip"; then
            log_error "Недопустимые метаданные миграции; пропускаю запись"
            ((failed_count++))
            continue
        fi
        if ! iptables -t nat -C CM_DNAT_RULES -p "$proto" --dport "$in_port" \
            -j DNAT --to-destination "$target_ip:$out_port" 2>/dev/null; then
            log_warn "Правило не найдено в CM_DNAT_RULES, пропускаю"
            ((failed_count++))
            continue
        fi
        
        # Получение интерфейса до создания правил.
        local iface=$(ip route get "$target_ip" 2>/dev/null | grep -oP 'dev \K\S+' | head -1)
        if [[ -z "$iface" ]]; then
            log_warn "Не удалось определить интерфейс для $target_ip"
            ((failed_count++))
            continue
        fi
        
        # Повторный запуск после частичного сбоя ищет уже перенесённое правило по спецификации iptables.
        local existing_spec=$(iptables -t nat -S CM_DNAT_RULES 2>/dev/null | grep -F -- "--dport $in_port " | grep -F -- "--to-destination $target_ip:$out_port" | grep -F -- '-m comment --comment "COMP_MANIYA:v3:' | head -1)
        local existing_marker=$(printf '%s\n' "$existing_spec" | sed -n 's/.*--comment "\(COMP_MANIYA:v3:[^"]*\):dnat".*/\1/p')
        if [[ -n "$existing_marker" ]]; then
            local existing_uuid="${existing_marker##*:}"
            # Сверяем фактические наборы правил через -S, а не -C, чтобы comment match не дал ложного результата.
            local input_ok fwd_in_ok fwd_out_ok masq_ok=0
            iptables -S CM_INPUT 2>/dev/null | grep -Fq -- "--comment \"$existing_marker:input\"" && input_ok=1
            iptables -S CM_FORWARD 2>/dev/null | grep -Fq -- "--comment \"$existing_marker:fwd:in\"" && fwd_in_ok=1
            iptables -S CM_FORWARD 2>/dev/null | grep -Fq -- "--comment \"$existing_marker:fwd:out\"" && fwd_out_ok=1
            iptables -t nat -S CM_SNAT_RULES 2>/dev/null | grep -Fq -- "--comment \"$existing_marker:masq\"" && masq_ok=1
            if [[ $input_ok -eq 1 && $fwd_in_ok -eq 1 && $fwd_out_ok -eq 1 && $masq_ok -eq 1 ]]; then
                save_rule_metadata_v3 "$proto" "$in_port" "$out_port" "$target_ip" "$name" "$existing_uuid" "$migrated_rules_file"
                ((migrated_count+=1))
                continue
            fi
            rollback_rule "$proto" "$in_port" "$out_port" "$target_ip" "$iface" "$existing_marker"
        fi
        
        # Генерация UUID для маркера
        local uuid=$(generate_uuid)
        local marker="COMP_MANIYA:v3:$uuid"
        
        # Сначала создаём и проверяем новое правило; старые правила пока не удаляем.
        # Создание INPUT с маркером; если команда не удалась, старое состояние не меняем.
        if ! iptables -A CM_INPUT -p "$proto" --dport "$in_port" -m comment --comment "$marker:input" -j ACCEPT; then
            log_error "Ошибка миграции INPUT для порта $in_port"
            ((failed_count++))
            continue
        fi
        
        if ! iptables -t nat -A CM_DNAT_RULES -p "$proto" --dport "$in_port" \
            -m comment --comment "$marker:dnat" \
            -j DNAT --to-destination "$target_ip:$out_port"; then
            log_error "Ошибка миграции DNAT для порта $in_port"
            iptables -D CM_INPUT -p "$proto" --dport "$in_port" -m comment --comment "$marker:input" -j ACCEPT 2>/dev/null || true
            ((failed_count++))
            continue
        fi
        
        local fwd_in_ok=0
        local fwd_out_ok=0
        iptables -A CM_FORWARD -p "$proto" -d "$target_ip" --dport "$out_port" \
            -m state --state NEW,ESTABLISHED,RELATED \
            -m comment --comment "$marker:fwd:in" -j ACCEPT && fwd_in_ok=1
        iptables -A CM_FORWARD -p "$proto" -s "$target_ip" --sport "$out_port" \
            -m state --state ESTABLISHED,RELATED \
            -m comment --comment "$marker:fwd:out" -j ACCEPT && fwd_out_ok=1
        if [[ $fwd_in_ok -ne 1 || $fwd_out_ok -ne 1 ]]; then
            log_error "Ошибка создания FORWARD правил при миграции"
            iptables -D CM_FORWARD -p "$proto" -d "$target_ip" --dport "$out_port" -m state --state NEW,ESTABLISHED,RELATED -m comment --comment "$marker:fwd:in" -j ACCEPT 2>/dev/null || true
            iptables -D CM_FORWARD -p "$proto" -s "$target_ip" --sport "$out_port" -m state --state ESTABLISHED,RELATED -m comment --comment "$marker:fwd:out" -j ACCEPT 2>/dev/null || true
            iptables -t nat -D CM_DNAT_RULES -p "$proto" --dport "$in_port" -m comment --comment "$marker:dnat" -j DNAT --to-destination "$target_ip:$out_port" 2>/dev/null || true
            iptables -D CM_INPUT -p "$proto" --dport "$in_port" -m comment --comment "$marker:input" -j ACCEPT 2>/dev/null || true
            ((failed_count++))
            continue
        fi
        
        # Новый точный SNAT
        if ! ensure_masquerade_for_interface "$iface" "$target_ip" "$proto" "$in_port" "$out_port" "$marker"; then
            log_error "Ошибка создания SNAT правила"
            iptables -D CM_FORWARD -p "$proto" -d "$target_ip" --dport "$out_port" -m state --state NEW,ESTABLISHED,RELATED -m comment --comment "$marker:fwd:in" -j ACCEPT 2>/dev/null || true
            iptables -D CM_FORWARD -p "$proto" -s "$target_ip" --sport "$out_port" -m state --state ESTABLISHED,RELATED -m comment --comment "$marker:fwd:out" -j ACCEPT 2>/dev/null || true
            iptables -t nat -D CM_DNAT_RULES -p "$proto" --dport "$in_port" -m comment --comment "$marker:dnat" -j DNAT --to-destination "$target_ip:$out_port" 2>/dev/null || true
            iptables -D CM_INPUT -p "$proto" --dport "$in_port" -m comment --comment "$marker:input" -j ACCEPT 2>/dev/null || true
            ((failed_count++))
            continue
        fi
        
        # Удаляем прежние немаркированные правила только после успешного нового набора.
        # Повторные миграции безопасны: не дублируем и не удаляем маркированные правила.
        local old_rule=$(iptables -t nat -S CM_DNAT_RULES 2>/dev/null | grep -F -- "--dport $in_port " | grep -F -- "--to-destination $target_ip:$out_port" | grep -v 'COMP_MANIYA:v3:' | head -1)
        if [[ -n "$old_rule" ]]; then
            iptables -t nat -D CM_DNAT_RULES -p "$proto" --dport "$in_port" -j DNAT --to-destination "$target_ip:$out_port" 2>/dev/null || true
            iptables -D CM_INPUT -p "$proto" --dport "$in_port" -j ACCEPT 2>/dev/null || true
            iptables -D CM_FORWARD -p "$proto" -d "$target_ip" --dport "$out_port" -m state --state NEW,ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || true
            iptables -D CM_FORWARD -p "$proto" -s "$target_ip" --sport "$out_port" -m state --state ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || true
            iptables -t nat -D CM_SNAT_RULES -d "$target_ip" -o "$iface" -j MASQUERADE 2>/dev/null || true
            iptables -t nat -D CM_SNAT_RULES -d "$target_ip" -j MASQUERADE 2>/dev/null || true
        fi

        # Сохранение метаданных v3
        save_rule_metadata_v3 "$proto" "$in_port" "$out_port" "$target_ip" "$name" "$uuid" "$migrated_rules_file"
        
        ((migrated_count+=1))
        log_success "Мигрировано: $proto $in_port → $target_ip:$out_port"
        
    done < "$legacy_rules_file"
    
    # Сохранение конфигурации
    netfilter-persistent save >/dev/null 2>&1 || true
    
    # Не отмечаем миграцию успешной, пока есть не перенесённые записи.
    if [[ $failed_count -gt 0 ]]; then
        log_error "Миграция не завершена: успешных $migrated_count, ошибок $failed_count. Старые метаданные сохранены; исправьте причины ошибок и повторите запуск."
        return 1
    fi
    cp "$legacy_rules_file" "$CM_STATE_DIR/rules.v2.backup" || { log_error "Не удалось сохранить исходные метаданные"; return 1; }
    mv "$migrated_rules_file" "$CM_RULES_FILE" || { log_error "Не удалось заменить метаданные"; return 1; }
    touch "$v3_marker" || { cp "$CM_STATE_DIR/rules.v2.backup" "$CM_RULES_FILE"; return 1; }
    log_success "═══════════════════════════════════════════════"
    log_success "  Миграция завершена!"
    log_success "  Успешно: $migrated_count | Ошибок: $failed_count"
    log_success "═══════════════════════════════════════════════"
    return 0
}

# Алиас для обратной совместимости
migrate_legacy_rules() {
    migrate_v2_to_v3
}

# Старая функция закомментирована для справки
# --- UI ФУНКЦИИ ---

show_promo() {
    clear
    echo ""
    echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${MAGENTA}║                 COMP_MANIYA KASKAD PRO v${CM_VERSION}                    ║${NC}"
    echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    echo -e "${CYAN}Telegram:${NC} https://t.me/computerchik"
    echo -e "${RED}YouTube:${NC} https://www.youtube.com/@comp_maniya"

    echo ""
    echo -e "${YELLOW}QR Telegram:${NC}"
    qrencode -t ANSIUTF8 "https://t.me/computerchik" 2>/dev/null || echo "[QR не доступен]"

    echo ""
    echo -e "${YELLOW}QR YouTube:${NC}"
    qrencode -t ANSIUTF8 "https://www.youtube.com/@comp_maniya" 2>/dev/null || echo "[QR не доступен]"

    echo ""
    read -p "Нажмите enter для настройки каскадного скрипта..."
}

show_instructions() {
    clear
    echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${MAGENTA}║             📚 ИНСТРУКЦИЯ: КАК НАСТРОИТЬ КАСКАД              ║${NC}"
    echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "${CYAN}ШАГ 1: Подготовка${NC}"
    echo -e "У вас должны быть данные от зарубежного сервера (VPN/Прокси и т.д.):"
    echo -e " - ${YELLOW}IP адрес${NC} (зарубежный)"
    echo -e " - ${YELLOW}Порт${NC} (на котором работает целевой сервис)"
    echo ""
    echo -e "${CYAN}ШАГ 2: Настройка этого сервера${NC}"
    echo -e "1. Выберите нужный пункт (${GREEN}1-3${NC} для стандартных или ${GREEN}4${NC} для кастомных)."
    echo -e "2. Введите ${YELLOW}IP${NC} и ${YELLOW}Порты${NC} (входящий и исходящий)."
    echo -e "3. Скрипт создаст 'мост' через этот VPS."
    echo ""
    echo -e "${CYAN}ШАГ 3: Настройка Клиента (Важно!)${NC}"
    echo -e "1. Откройте приложение клиента."
    echo -e "2. В настройках соединения найдите поле ${YELLOW}Endpoint / Адрес сервера${NC}."
    echo -e "3. Замените зарубежный IP на ${GREEN}IP ЭТОГО СЕРВЕРА${NC}."
    echo -e "4. Если вы использовали разные порты в правиле №4, укажите Входящий порт."
    echo ""
    echo -e "${GREEN}Готово! Теперь трафик идет: Клиент -> Этот Сервер -> Зарубеж.${NC}"
    echo ""
    read -p "Нажмите Enter, чтобы вернуться в меню..."
}

show_help() {
    clear
    echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${MAGENTA}║                   СПРАВКА COMP_MANIYA                         ║${NC}"
    echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "${CYAN}Основные команды:${NC}"
    echo ""
    echo "  compmaniya              - Открыть интерактивное меню"
    echo "  compmaniya --help       - Показать эту справку"
    echo "  compmaniya --version    - Версия скрипта"
    echo "  compmaniya --status     - Статус текущих правил"
    echo ""
    echo -e "${CYAN}Меню опции:${NC}"
    echo ""
    echo "  1-3  - Быстрая настройка стандартных протоколов (WireGuard, VLESS, MTProto)"
    echo "  4    - Кастомное правило (любой TCP/UDP порт)"
    echo "  5    - Просмотр активных правил"
    echo "  6    - Удалить одно правило"
    echo "  7    - Полная очистка (удалить ВСЕ правила COMP_MANIYA)"
    echo "  8-19 - Утилиты (backup, restore, мониторинг и т.д.)"
    echo ""
    echo -e "${YELLOW}Важно:${NC}"
    echo "  - Все операции изолированы в цепочках CM_*"
    echo "  - UFW, Docker, Fail2ban НЕ затрагиваются"
    echo "  - SSH защищен от блокировки"
    echo ""
    read -p "Нажмите Enter для возврата в меню..."
}

# --- КОНФИГУРИРОВАНИЕ ПРАВИЛ ---

configure_rule_auto_detect() {
    local PROTO=$1
    local NAME=$2
    local MODE=$3
    local attempts=3
    local ip_type

    echo -e "\n${CYAN}--- Настройка $NAME ($PROTO) ---${NC}"

    while [[ $attempts -gt 0 ]]; do
        echo -e "Введите IP адрес назначения (целевой сервер):"
        read -p "> " TARGET_IP

        ip_type=$(get_ip_type "$TARGET_IP")

        if [[ "$ip_type" == "invalid" ]]; then
            ((attempts--))
            if [[ $attempts -gt 0 ]]; then
                echo -e "${RED}Ошибка: введите корректный IPv4 или IPv6 адрес! (осталось попыток: $attempts)${NC}"
            else
                echo -e "${RED}[ERROR] Максимум 3 попытки исчерпаны. Отмена.${NC}"
                read -p "Нажмите Enter..."
                return 1
            fi
            continue
        fi

        if [[ "$ip_type" == "ipv4" ]]; then
            # IPv4: вызвать нужную функцию
            if [[ "$MODE" == "different_ports" ]]; then
                configure_rule_with_different_ports "$PROTO" "$NAME" "$TARGET_IP"
            else
                configure_rule "$PROTO" "$NAME" "$TARGET_IP"
            fi
            return $?
        fi

        if [[ "$ip_type" == "ipv6" ]]; then
            # IPv6: показать сообщение и создать IPv4→IPv6 каскад
            echo -e "${CYAN}[*] Обнаружен IPv6, создаю IPv4→IPv6 каскад...${NC}"
            
            if [[ "$MODE" == "different_ports" ]]; then
                configure_ipv4_to_ipv6_rule "$PROTO" "true" "$TARGET_IP"
            else
                configure_ipv4_to_ipv6_rule "$PROTO" "false" "$TARGET_IP"
            fi
            return $?
        fi
    done
}

configure_rule() {
    local PROTO=$1
    local NAME=$2
    local TARGET_IP=$3

    echo -e "\n${CYAN}--- Настройка $NAME ($PROTO) ---${NC}"
    
    # Если TARGET_IP не передана, спросить (для обратной совместимости)
    if [[ -z "$TARGET_IP" ]]; then
        while true; do
            echo -e "Введите IP адрес назначения (целевой сервер):"
            read -p "> " TARGET_IP
            if validate_ipv4 "$TARGET_IP"; then 
                break
            fi
            echo -e "${RED}Ошибка: введите корректный IPv4 адрес!${NC}"
        done
    fi

    while true; do
        echo -e "Введите Порт (одинаковый для входа и выхода):"
        read -p "> " PORT
        if validate_port "$PORT"; then 
            break
        fi
        echo -e "${RED}Ошибка: порт должен быть от 1 до 65535!${NC}"
    done

    # Проверка конфликта с SSH
    if check_ssh_port_conflict "$PORT"; then
        if [[ "$PROTO" == "tcp" ]]; then
            echo -e "${RED}[ERROR] ⚠️  ЗАПРЕЩЕНО! Порт $PORT совпадает с SSH портом!${NC}"
            echo -e "${RED}Это заблокирует ваш доступ к серверу.${NC}"
            read -p "Нажмите Enter..."
            return 1
        fi
    fi
    
    # Проверка занятости локального порта
    if ! check_port_available_local "$PORT" "$PROTO"; then
        echo -e "${RED}[ERROR] Порт $PORT/$PROTO уже используется на этом сервере!${NC}"
        read -p "Нажмите Enter..."
        return 1
    fi

    if check_rule_port_conflict "$PORT"; then
        echo -e "${RED}[ERROR] Порт $PORT уже используется в другом правиле COMP_MANIYA!${NC}"
        read -p "Нажмите Enter..."
        return 1
    fi
    
    apply_iptables_rules "$PROTO" "$PORT" "$PORT" "$TARGET_IP" "$NAME"
}

configure_rule_with_different_ports() {
    local PROTO=$1
    local NAME=$2
    local TARGET_IP=$3

    echo -e "\n${CYAN}--- Настройка $NAME ($PROTO) - разные порты ---${NC}"

    while true; do
        echo -e "Введите ${YELLOW}ВХОДЯЩИЙ Порт${NC} (на этом сервере):"
        read -p "> " IN_PORT
        if validate_port "$IN_PORT"; then 
            break
        fi
        echo -e "${RED}Ошибка: порт должен быть от 1 до 65535!${NC}"
    done

    # Проверка конфликта с SSH
    if check_ssh_port_conflict "$IN_PORT"; then
        if [[ "$PROTO" == "tcp" ]]; then
            echo -e "${RED}[ERROR] ⚠️  ЗАПРЕЩЕНО! Входящий порт $IN_PORT совпадает с SSH портом!${NC}"
            echo -e "${RED}Это заблокирует ваш доступ к серверу.${NC}"
            read -p "Нажмите Enter..."
            return 1
        fi
    fi
    
    # Проверка занятости локального входящего порта
    if ! check_port_available_local "$IN_PORT" "$PROTO"; then
        echo -e "${RED}[ERROR] Входящий порт $IN_PORT/$PROTO уже используется!${NC}"
        read -p "Нажмите Enter..."
        return 1
    fi

    if check_rule_port_conflict "$IN_PORT"; then
        echo -e "${RED}[ERROR] Порт $IN_PORT уже используется в другом правиле COMP_MANIYA!${NC}"
        read -p "Нажмите Enter..."
        return 1
    fi

    while true; do
        echo -e "Введите ${YELLOW}ИСХОДЯЩИЙ Порт${NC} (на целевом сервере):"
        read -p "> " OUT_PORT
        if validate_port "$OUT_PORT"; then 
            break
        fi
        echo -e "${RED}Ошибка: порт должен быть от 1 до 65535!${NC}"
    done
    
    apply_iptables_rules "$PROTO" "$IN_PORT" "$OUT_PORT" "$TARGET_IP" "$NAME"
}

configure_custom_rule() {
    echo -e "\n${CYAN}--- 🛠 Универсальное кастомное правило ---${NC}"
    echo -e "${WHITE}Подходит для перенаправления ЛЮБЫХ протоколов (SSH, RDP, нестандартные порты).${NC}\n"

    while true; do
        echo -e "Выберите протокол (${YELLOW}tcp${NC} или ${YELLOW}udp${NC}):"
        read -p "> " PROTO
        if [[ "$PROTO" == "tcp" || "$PROTO" == "udp" ]]; then 
            break
        fi
        echo -e "${RED}Ошибка: введите tcp или udp!${NC}"
    done

    while true; do
        echo -e "Введите IP адрес назначения (целевой сервер):"
        read -p "> " TARGET_IP
        if validate_ipv4 "$TARGET_IP"; then 
            break
        fi
        echo -e "${RED}Ошибка: введите корректный IPv4 адрес!${NC}"
    done

    while true; do
        echo -e "Введите ${YELLOW}ВХОДЯЩИЙ Порт${NC} (на этом сервере):"
        read -p "> " IN_PORT
        if validate_port "$IN_PORT"; then 
            break
        fi
        echo -e "${RED}Ошибка: порт должен быть от 1 до 65535!${NC}"
    done

    # Проверка конфликта с SSH
    if check_ssh_port_conflict "$IN_PORT"; then
        if [[ "$PROTO" == "tcp" ]]; then
            echo -e "${RED}[ERROR] ⚠️  ЗАПРЕЩЕНО! Входящий порт $IN_PORT совпадает с SSH портом!${NC}"
            echo -e "${RED}Это заблокирует ваш доступ к серверу.${NC}"
            read -p "Нажмите Enter..."
            return 1
        fi
    fi
    
    # Проверка занятости локального входящего порта
    if ! check_port_available_local "$IN_PORT" "$PROTO"; then
        echo -e "${RED}[ERROR] Входящий порт $IN_PORT/$PROTO уже используется!${NC}"
        read -p "Нажмите Enter..."
        return 1
    fi

    if check_rule_port_conflict "$IN_PORT"; then
        echo -e "${RED}[ERROR] Порт $IN_PORT уже используется в другом правиле COMP_MANIYA!${NC}"
        read -p "Нажмите Enter..."
        return 1
    fi

    while true; do
        echo -e "Введите ${YELLOW}ИСХОДЯЩИЙ Порт${NC} (на целевом сервере):"
        read -p "> " OUT_PORT
        if validate_port "$OUT_PORT"; then 
            break
        fi
        echo -e "${RED}Ошибка: порт должен быть от 1 до 65535!${NC}"
    done
    
    apply_iptables_rules "$PROTO" "$IN_PORT" "$OUT_PORT" "$TARGET_IP" "Custom Rule"
}

# --- IPv4 → IPv6 КАСКАД (socat) ---

configure_ipv4_to_ipv6_rule() {
    local PROTO=$1
    local ALLOW_DIFFERENT_PORTS=$2
    local TARGET_IP6=$3
    local PROTO_UPPER=$(echo "$PROTO" | tr '[:lower:]' '[:upper:]')

    echo -e "\n${CYAN}--- 🔀 IPv4 → IPv6 каскад ($PROTO_UPPER) ---${NC}"
    echo -e "${WHITE}Клиент подключается по IPv4 к этому серверу,"
    echo -e "трафик перенаправляется на целевой сервер по IPv6.${NC}\n"

    local SERVER_IP
    SERVER_IP=$(curl -s -4 ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')
    echo -e "IP этого сервера (IPv4): ${GREEN}${SERVER_IP}${NC}\n"

    echo -e "${YELLOW}[*] Проверка поддержки IPv6 на этом сервере...${NC}"
    if ! ip -6 addr show | grep -q "inet6"; then
        echo -e "${RED}[ERROR] Этот сервер не поддерживает IPv6. Каскад не создан.${NC}"
        read -p "Нажмите Enter для возврата в меню..."
        return 1
    fi
    echo -e "${GREEN}[OK] IPv6 поддержка найдена.${NC}\n"

    while true; do
        if [[ "$ALLOW_DIFFERENT_PORTS" == "true" ]]; then
            echo -e "Введите ${YELLOW}ВХОДЯЩИЙ Порт${NC} (на этом сервере):"
        else
            echo -e "Введите ${YELLOW}Порт${NC} (одинаковый для входа и выхода):"
        fi
        read -p "> " IN_PORT
        if validate_port "$IN_PORT"; then 
            break
        fi
        echo -e "${RED}Ошибка: порт должен быть от 1 до 65535!${NC}"
    done

    # Проверка конфликта с SSH
    if check_ssh_port_conflict "$IN_PORT"; then
        if [[ "$PROTO" == "tcp" ]]; then
            echo -e "${RED}[ERROR] ⚠️  ЗАПРЕЩЕНО! Входящий порт $IN_PORT совпадает с SSH портом!${NC}"
            read -p "Нажмите Enter..."
            return 1
        fi
    fi
    
    # Проверка занятости локального порта
    if ! check_port_available_local "$IN_PORT" "$PROTO"; then
        echo -e "${RED}[ERROR] Порт $IN_PORT/$PROTO уже используется!${NC}"
        read -p "Нажмите Enter..."
        return 1
    fi

    if check_rule_port_conflict "$IN_PORT"; then
        echo -e "${RED}[ERROR] Порт $IN_PORT уже используется в другом правиле COMP_MANIYA!${NC}"
        read -p "Нажмите Enter..."
        return 1
    fi

    # Спросить выходящий порт, если требуются разные порты
    local OUT_PORT="$IN_PORT"
    if [[ "$ALLOW_DIFFERENT_PORTS" == "true" ]]; then
        while true; do
            echo -e "Введите ${YELLOW}ИСХОДЯЩИЙ Порт${NC} (на целевом сервере IPv6):"
            read -p "> " OUT_PORT
            if validate_port "$OUT_PORT"; then 
                break
            fi
            echo -e "${RED}Ошибка: порт должен быть от 1 до 65535!${NC}"
        done
    fi

    # Если TARGET_IP6 не передана, спросить её
    if [[ -z "$TARGET_IP6" ]]; then
        while true; do
            echo -e "Введите ${YELLOW}IPv6 адрес${NC} назначения (например: 2001:db8::1):"
            read -p "> " TARGET_IP6
            if validate_ipv6 "$TARGET_IP6"; then 
                break
            fi
            echo -e "${RED}Ошибка: введите корректный IPv6 адрес!${NC}"
        done
    fi

    if ! validate_ipv6 "$TARGET_IP6" || ! validate_port "$IN_PORT" || ! validate_port "$OUT_PORT" || [[ "$PROTO" != "tcp" && "$PROTO" != "udp" ]]; then
        log_error "Недопустимые параметры для systemd unit"
        return 1
    fi
    local SVC_NAME="socat-ipv6-${IN_PORT}-${PROTO}"
    local SVC_FILE="/etc/systemd/system/${SVC_NAME}.service"

    if [[ -e "$SVC_FILE" ]] && ! grep -Fq 'COMP_MANIYA-OWNER' "$SVC_FILE"; then
        echo -e "${RED}[ERROR] Имя systemd-службы уже занято сторонним unit: $SVC_NAME${NC}"
        return 1
    fi

    if [[ "$PROTO" == "tcp" ]]; then
        local SOCAT_CMD="socat TCP4-LISTEN:${IN_PORT},bind=0.0.0.0,fork,reuseaddr TCP6:[${TARGET_IP6}]:${OUT_PORT}"
    else
        local SOCAT_CMD="socat UDP4-LISTEN:${IN_PORT},bind=0.0.0.0,fork,reuseaddr UDP6:[${TARGET_IP6}]:${OUT_PORT}"
    fi

    local unit_tmp=$(mktemp)
    cat > "$unit_tmp" <<EOF
[Unit]
Description=COMP_MANIYA-OWNER socat IPv4->IPv6 forward port ${IN_PORT}/${PROTO} to [${TARGET_IP6}]:${OUT_PORT}
After=network.target

[Service]
Type=simple
ExecStart=${SOCAT_CMD}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

    # Безопасная установка без перезаписи чужого файла по совпавшему имени.
    if ! install -m 0644 "$unit_tmp" "$SVC_FILE"; then
        rm -f "$unit_tmp"
        log_error "Не удалось установить unit-файл"
        return 1
    fi
    rm -f "$unit_tmp"
    systemctl daemon-reload
    if ! systemctl enable "$SVC_NAME" > /dev/null 2>&1; then
        echo -e "${RED}[ERROR] Ошибка при включении сервиса${NC}"
        systemctl disable "$SVC_NAME" >/dev/null 2>&1 || true
        rm -f "$SVC_FILE"
        systemctl daemon-reload
        return 1
    fi
    
    if ! systemctl restart "$SVC_NAME"; then
        echo -e "${RED}[ERROR] Ошибка при запуске socat${NC}"
        systemctl disable "$SVC_NAME" >/dev/null 2>&1 || true
        rm -f "$SVC_FILE"
        systemctl daemon-reload
        return 1
    fi
    
    # Проверка, что сервис запустился
    sleep 1
    if ! systemctl is-active --quiet "$SVC_NAME"; then
        echo -e "${RED}[ERROR] Сервис socat не запустился. Статус:${NC}"
        systemctl status "$SVC_NAME" | head -10
        rm -f "$SVC_FILE"
        systemctl daemon-reload
        return 1
    fi

    if ! iptables -A CM_INPUT -p "$PROTO" --dport "$IN_PORT" -m comment --comment "COMP_MANIYA:socat:$SVC_NAME" -j ACCEPT; then
        systemctl stop "$SVC_NAME" >/dev/null 2>&1 || true
        systemctl disable "$SVC_NAME" >/dev/null 2>&1 || true
        rm -f "$SVC_FILE"
        systemctl daemon-reload
        return 1
    fi
    if ! iptables -D INPUT -p "$PROTO" --dport "$IN_PORT" -j ACCEPT 2>/dev/null; then
        true  # Может не быть старого правила
    fi
    
    # UFW: допустить только если активен
    if command -v ufw &> /dev/null && ufw status | grep -q "Status: active"; then
        ufw allow "$IN_PORT"/"$PROTO" comment "COMP_MANIYA:socat:$SVC_NAME" >/dev/null 2>&1 || true
    fi
    
    # Проверка доступности целевого IPv6 адреса (файрвол уже открыт)
    echo -e "${YELLOW}[*] Проверка доступности целевого IPv6 адреса [${TARGET_IP6}]:${OUT_PORT}/${PROTO}...${NC}"
    local port_ok=0
    if [[ "$PROTO" == "tcp" ]]; then
        check_tcp_port_reachable "$TARGET_IP6" "$OUT_PORT" && port_ok=1
    else
        check_udp_port_reachable "$TARGET_IP6" "$OUT_PORT" && port_ok=1
    fi
    if [[ $port_ok -eq 0 ]]; then
        echo -e "${YELLOW}[!] TCP/UDP порт на IPv6 может быть недоступен.${NC}"
        read -p "Продолжить? (y/n): " continue_anyway
        if [[ "$continue_anyway" != "y" ]]; then
            systemctl stop "$SVC_NAME" >/dev/null 2>&1 || true
            systemctl disable "$SVC_NAME" >/dev/null 2>&1 || true
            iptables -D CM_INPUT -p "$PROTO" --dport "$IN_PORT" -m comment --comment "COMP_MANIYA:socat:$SVC_NAME" -j ACCEPT 2>/dev/null || true
            rm -f "$SVC_FILE"
            systemctl daemon-reload
            if command -v ufw &> /dev/null && ufw status | grep -q "Status: active"; then
                ufw --force delete allow "$IN_PORT/$PROTO" comment "COMP_MANIYA:socat:$SVC_NAME" >/dev/null 2>&1 || true
            fi
            return 1
        fi
    else
        echo -e "${GREEN}[OK] Целевой адрес доступен.${NC}\n"
    fi
    
    netfilter-persistent save > /dev/null 2>&1 || true

    echo -e "${GREEN}[SUCCESS] IPv4→IPv6 каскад настроен!${NC}"
    if [[ "$OUT_PORT" != "$IN_PORT" ]]; then
        echo -e "$PROTO_UPPER: ${SERVER_IP}:${IN_PORT} (IPv4) -> [${TARGET_IP6}]:${OUT_PORT} (IPv6)"
    else
        echo -e "$PROTO_UPPER: ${SERVER_IP}:${IN_PORT} (IPv4) -> [${TARGET_IP6}]:${IN_PORT} (IPv6)"
    fi
    read -p "Нажмите Enter для возврата в меню..."
}

# --- ПРИМЕНЕНИЕ ПРАВИЛ IPTABLES (БЕЗОПАСНО) ---

# Откат только правил с маркерами COMP_MANIYA; shell-код не вычисляется.
rollback_rule() {
    local proto=$1 in_port=$2 out_port=$3 target_ip=$4 iface=$5 marker=$6
    iptables -D CM_INPUT -p "$proto" --dport "$in_port" -m comment --comment "$marker:input" -j ACCEPT 2>/dev/null || true
    iptables -t nat -D CM_DNAT_RULES -p "$proto" --dport "$in_port" -m comment --comment "$marker:dnat" -j DNAT --to-destination "$target_ip:$out_port" 2>/dev/null || true
    iptables -D CM_FORWARD -p "$proto" -d "$target_ip" --dport "$out_port" -m state --state NEW,ESTABLISHED,RELATED -m comment --comment "$marker:fwd:in" -j ACCEPT 2>/dev/null || true
    iptables -D CM_FORWARD -p "$proto" -s "$target_ip" --sport "$out_port" -m state --state ESTABLISHED,RELATED -m comment --comment "$marker:fwd:out" -j ACCEPT 2>/dev/null || true
    iptables -t nat -D CM_SNAT_RULES -p "$proto" -d "$target_ip" -o "$iface" --dport "$out_port" -m conntrack --ctstate DNAT --ctorigdstport "$in_port" -m comment --comment "$marker:masq" -j MASQUERADE 2>/dev/null || true
}

execute_rollback() {
    log_warn "⚠️  Выполнение отката транзакции..."
    rollback_rule "$1" "$2" "$3" "$4" "$5" "$6"
    log_error "Откат выполнен, правило не применено"
}

apply_iptables_rules() {
    local proto=$1 in_port=$2 out_port=$3 target_ip=$4 name=$5
    local uuid=$(generate_uuid)
    local marker="COMP_MANIYA:v3:$uuid"

    [[ "$proto" == "tcp" || "$proto" == "udp" ]] && validate_port "$in_port" && validate_port "$out_port" && validate_ipv4 "$target_ip" || { log_error "Недопустимые параметры правила"; return 1; }
    [[ "$name" != *'|'* && "$name" != *$'\n'* && ${#name} -le 128 ]] || { log_error "Недопустимое имя правила"; return 1; }

    if check_rule_port_conflict "$in_port"; then
        log_error "Порт $in_port уже используется в другом правиле COMP_MANIYA"
        return 1
    fi
    
    log_info "Применение правила: $name"
    log_info "  $proto: $in_port → $target_ip:$out_port"
    
    # Определение исходящего интерфейса
    local iface=$(ip route get "$target_ip" 2>/dev/null | grep -oP 'dev \K\S+' | head -1)
    if [[ -z "$iface" ]]; then
        log_error "Не удалось определить маршрут к $target_ip"
        return 1
    fi
    log_debug "Исходящий интерфейс: $iface"
    
    # === ТРАНЗАКЦИЯ НАЧАЛО ===
    
    # 1. INPUT правило
    if ! iptables -A CM_INPUT -p "$proto" --dport "$in_port" \
        -m comment --comment "$marker:input" -j ACCEPT; then
        log_error "Ошибка: CM_INPUT"
        return 1
    fi
    
    # 2. DNAT правило
    if ! iptables -t nat -A CM_DNAT_RULES -p "$proto" --dport "$in_port" \
        -m comment --comment "$marker:dnat" \
        -j DNAT --to-destination "$target_ip:$out_port"; then
        log_error "Ошибка: CM_DNAT_RULES"
        iptables -D CM_INPUT -p "$proto" --dport "$in_port" -m comment --comment "$marker:input" -j ACCEPT 2>/dev/null || true
        return 1
    fi
    
    # 3. FORWARD входящее
    if ! iptables -A CM_FORWARD -p "$proto" -d "$target_ip" --dport "$out_port" \
        -m state --state NEW,ESTABLISHED,RELATED \
        -m comment --comment "$marker:fwd:in" -j ACCEPT; then
        log_error "Ошибка: CM_FORWARD (входящее)"
        execute_rollback "$proto" "$in_port" "$out_port" "$target_ip" "$iface" "$marker"
        return 1
    fi
    
    # 4. FORWARD исходящее
    if ! iptables -A CM_FORWARD -p "$proto" -s "$target_ip" --sport "$out_port" \
        -m state --state ESTABLISHED,RELATED \
        -m comment --comment "$marker:fwd:out" -j ACCEPT; then
        log_error "Ошибка: CM_FORWARD (исходящее)"
        execute_rollback "$proto" "$in_port" "$out_port" "$target_ip" "$iface" "$marker"
        return 1
    fi
    
    # 5. MASQUERADE для точного перенаправляемого потока
    if ! ensure_masquerade_for_interface "$iface" "$target_ip" "$proto" "$in_port" "$out_port" "$marker"; then
        log_error "Ошибка: MASQUERADE"
        execute_rollback "$proto" "$in_port" "$out_port" "$target_ip" "$iface" "$marker"
        return 1
    fi
    
    # 6. UFW (опционально)
    local ufw_added=0
    if command -v ufw &>/dev/null && ufw status | grep -q "Status: active"; then
        if ufw allow "$in_port/$proto" comment "$marker" >/dev/null 2>&1; then
            ufw_added=1
        else
            log_warn "UFW: не удалось добавить правило"
        fi
    fi
    
    # 7. Проверка доступности целевого порта (файрвол уже открыт)
    log_info "Проверка доступности ${target_ip}:${out_port}/${proto}..."
    local port_ok=0
    if [[ "$proto" == "tcp" ]]; then
        check_tcp_port_reachable "$target_ip" "$out_port" && port_ok=1
    else
        check_udp_port_reachable "$target_ip" "$out_port" && port_ok=1
    fi
    if [[ $port_ok -eq 0 ]]; then
        log_warn "Порт ${target_ip}:${out_port}/${proto} недоступен (возможно, файрвол целевого сервера)."
        read -p "Продолжить всё равно? (y/n): " continue_anyway
        if [[ "$continue_anyway" != "y" ]]; then
            execute_rollback "$proto" "$in_port" "$out_port" "$target_ip" "$iface" "$marker"
            if [[ $ufw_added -eq 1 ]]; then
                ufw --force delete allow "$in_port/$proto" comment "$marker" >/dev/null 2>&1 || true
            fi
            return 1
        fi
    else
        log_success "[OK] Целевой порт доступен"
    fi
    
    # === ТРАНЗАКЦИЯ COMMIT ===
    if ! netfilter-persistent save >/dev/null 2>&1; then
        log_warn "netfilter-persistent save: ошибка"
    fi
    
    # Сохранение метаданных v3
    save_rule_metadata_v3 "$proto" "$in_port" "$out_port" "$target_ip" "$name" "$uuid"
    
    log_success "✓ Правило применено успешно"
    log_info "  UUID: $uuid"
    echo -e "${GREEN}[SUCCESS] $name настроен!${NC}"
    echo -e "$proto: Вход $in_port -> Выход $target_ip:$out_port"
    read -p "Нажмите Enter для возврата в меню..."
    
    return 0
}

# --- СПИСОК ПРАВИЛ ---

list_active_rules() {
    echo -e "\n${CYAN}--- Активные переадресации COMP_MANIYA ---${NC}"

    SERVER_IP=$(curl -s -4 ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}')

    echo -e "${MAGENTA}Сервер каскада:${NC} ${GREEN}${SERVER_IP}${NC}"
    echo ""
    echo -e "${MAGENTA}IPv4 Правила (ВХОД -> ВЫХОД):${NC}"
    echo ""

    local count=0
    iptables -t nat -S CM_DNAT_RULES 2>/dev/null | grep "DNAT" | while read -r line ; do
        l_port=$(echo "$line" | grep -oP '(?<=--dport )\d+')
        l_proto=$(echo "$line" | grep -oP '(?<=-p )\w+')
        l_dest=$(echo "$line" | grep -oP '(?<=--to-destination )[\d\.:]+')

        if [[ -n "$l_port" ]]; then
            echo -e "${CYAN}${SERVER_IP}:${l_port}${NC} (${YELLOW}${l_proto}${NC}) -> ${GREEN}${l_dest}${NC}"
            ((count++))
        fi
    done

    local has_ipv6=0
    echo ""
    for svc_file in /etc/systemd/system/socat-ipv6-*.service; do
        [[ -f "$svc_file" ]] || continue
        if [[ $has_ipv6 -eq 0 ]]; then
            echo -e "${MAGENTA}IPv4 → IPv6 каскады (socat):${NC}"
            has_ipv6=1
        fi
        local svc_name=$(basename "$svc_file" .service)
        local desc=$(grep -oP '(?<=to \[).*(?=\])' "$svc_file" | head -1)
        local port=$(echo "$svc_name" | grep -oP '(?<=socat-ipv6-)\d+')
        local proto=$(echo "$svc_name" | sed 's/socat-ipv6-[0-9]*-//')
        local dest_port=$(grep -oP '(?<=\]:)\d+' "$svc_file" | head -1)
        local status=$(systemctl is-active "$svc_name" 2>/dev/null)
        if [[ "$status" == "active" ]]; then
            local status_str="${GREEN}active${NC}"
        else
            local status_str="${RED}${status}${NC}"
        fi
        echo -e "${CYAN}${SERVER_IP}:${port}${NC} (${YELLOW}${proto}${NC}) -> ${GREEN}[${desc}]:${dest_port}${NC} [$status_str]"
    done
    echo ""

    read -p "Нажмите Enter..."
}

# --- УДАЛЕНИЕ ОДНОГО ПРАВИЛА ---

delete_single_rule() {
    echo -e "\n${CYAN}--- Удаление правила ---${NC}"
    declare -a RULES_LIST
    declare -a RULES_TYPE
    declare -a RULES_LINE_NUM
    local i=1

    # Парсинг через -L с --line-numbers для получения номеров строк
    while read -r line; do
        # Пропустить заголовок и пустые строки
        [[ "$line" =~ ^Chain ]] && continue
        [[ "$line" =~ ^num ]] && continue
        [[ -z "$line" ]] && continue
        
        # Формат: num target prot opt source dest [options]
        local line_num=$(echo "$line" | awk '{print $1}')
        local target=$(echo "$line" | awk '{print $2}')
        local l_proto=$(echo "$line" | awk '{print $3}')
        
        # Проверка что это DNAT правило
        [[ "$target" != "DNAT" ]] && continue
        
        # Извлечь порт (dpt:XXXX)
        local l_port=$(echo "$line" | grep -oP '(?<=dpt:)\d+')
        
        # Извлечь назначение (to:IP:PORT)
        local l_dest=$(echo "$line" | grep -oP '(?<=to:)[\d\.:]+')
        
        if [[ -n "$l_port" && -n "$l_dest" && -n "$line_num" ]]; then
            RULES_LIST[$i]="$l_port|$l_proto|$l_dest"
            RULES_TYPE[$i]="iptables"
            RULES_LINE_NUM[$i]="$line_num"
            echo -e "${YELLOW}[$i]${NC} Вход: $l_port ($l_proto) -> Выход: $l_dest"
            ((i++))
        fi
    done < <(iptables -t nat -L CM_DNAT_RULES --line-numbers -n 2>/dev/null)

    for svc_file in /etc/systemd/system/socat-ipv6-*.service; do
        [[ -f "$svc_file" ]] || continue
        local svc_name=$(basename "$svc_file" .service)
        local port=$(echo "$svc_name" | grep -oP '(?<=socat-ipv6-)\d+')
        local proto=$(echo "$svc_name" | sed 's/socat-ipv6-[0-9]*-//')
        local dest_ip=$(grep -oP '(?<=\[)[0-9a-fA-F:]+(?=\])' "$svc_file" | head -1)
        local dest_port=$(grep -oP '(?<=\]:)\d+' "$svc_file" | head -1)
        RULES_LIST[$i]="${svc_name}"
        RULES_TYPE[$i]="socat"
        echo -e "${YELLOW}[$i]${NC} Вход: $port ($proto) -> IPv6: [${dest_ip}]:${dest_port}"
        ((i++))
    done

    if [ ${#RULES_LIST[@]} -eq 0 ]; then
        echo -e "${RED}Нет активных правил.${NC}"
        read -p "Нажмите Enter..."
        return
    fi

    echo ""
    read -p "Номер правила для удаления (0 отмена): " rule_num
    if [[ "$rule_num" == "0" || -z "${RULES_LIST[$rule_num]}" ]]; then return; fi

    if [[ "${RULES_TYPE[$rule_num]}" == "socat" ]]; then
        local svc_name="${RULES_LIST[$rule_num]}"
        local svc_file="/etc/systemd/system/${svc_name}.service"
        local port=$(echo "$svc_name" | grep -oP '(?<=socat-ipv6-)\d+')
        local proto=$(echo "$svc_name" | grep -oP '(?<=socat-ipv6-\d{1,5}-).+')
        if ! grep -Fq 'COMP_MANIYA-OWNER' "$svc_file"; then
            echo -e "${RED}[ERROR] Служба не подтверждена как принадлежащая COMP_MANIYA${NC}"
            return 1
        fi
        echo -e "${YELLOW}[*] Остановка сервиса ${svc_name}...${NC}"
        systemctl stop "$svc_name" 2>/dev/null || true
        systemctl disable "$svc_name" > /dev/null 2>&1 || true
        iptables -D CM_INPUT -p "$proto" --dport "$port" -m comment --comment "COMP_MANIYA:socat:$svc_name" -j ACCEPT 2>/dev/null || true
        rm -f "$svc_file"
        systemctl daemon-reload
        if command -v ufw &> /dev/null && ufw status | grep -q "Status: active"; then
            ufw --force delete allow "$port/$proto" comment "COMP_MANIYA:socat:$svc_name" >/dev/null 2>&1 || true
        fi
        
        netfilter-persistent save > /dev/null 2>&1 || true
        echo -e "${GREEN}[OK] IPv4→IPv6 правило удалено.${NC}"
    else
        IFS='|' read -r d_port d_proto d_dest <<< "${RULES_LIST[$rule_num]}"
        local target_ip="${d_dest%:*}"
        local target_port="${d_dest#*:}"
        local line_num="${RULES_LINE_NUM[$rule_num]}"
        
        echo -e "${YELLOW}[*] Удаление правил для ${d_dest}...${NC}"
        
        # 1. Удаление DNAT правила
        local rule_spec=$(iptables -t nat -S CM_DNAT_RULES 2>/dev/null | grep -F -- "--dport $d_port " | grep -F -- "--to-destination $d_dest" | grep -F -- '-m comment --comment "COMP_MANIYA:v3:' | head -1)
        local rule_comment=$(printf '%s\n' "$rule_spec" | sed -n 's/.*--comment "\(COMP_MANIYA:v3:[^"]*\):dnat".*/\1/p')
        local dnat_deleted=false
        if [[ -n "$rule_comment" ]] && iptables -t nat -D CM_DNAT_RULES -p "$d_proto" --dport "$d_port" -m comment --comment "$rule_comment:dnat" -j DNAT --to-destination "$d_dest" 2>/dev/null; then
            dnat_deleted=true
        fi
        
        # Fallback: удаление по параметрам (обратная совместимость)
        if [[ "$dnat_deleted" == false ]]; then
            echo -e "${RED}[ERROR] Не удалось идентифицировать DNAT правило COMP_MANIYA; удаление отменено.${NC}"
            read -p "Нажмите Enter..."
            return 1
        fi
        
        # Удалить связанные правила только по уникальному маркеру COMP_MANIYA.
        if [[ -n "$rule_comment" ]]; then
            local route_iface=$(ip route get "$target_ip" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}')
            iptables -t nat -D CM_SNAT_RULES -p "$d_proto" -d "$target_ip" -o "$route_iface" \
                --dport "$target_port" -m comment --comment "$rule_comment:masq" -j MASQUERADE 2>/dev/null || true
            iptables -D CM_INPUT -p "$d_proto" --dport "$d_port" -m comment --comment "$rule_comment:input" -j ACCEPT 2>/dev/null || true
            iptables -D CM_FORWARD -p "$d_proto" -d "$target_ip" --dport "$target_port" -m state --state NEW,ESTABLISHED,RELATED -m comment --comment "$rule_comment:fwd:in" -j ACCEPT 2>/dev/null || true
            iptables -D CM_FORWARD -p "$d_proto" -s "$target_ip" --sport "$target_port" -m state --state ESTABLISHED,RELATED -m comment --comment "$rule_comment:fwd:out" -j ACCEPT 2>/dev/null || true
        fi

        # 5. Удалить UFW правило если активен
        if [[ -n "$rule_comment" ]] && command -v ufw &> /dev/null && ufw status | grep -q "Status: active"; then
            ufw --force delete allow "$d_port"/"$d_proto" comment "$rule_comment" >/dev/null 2>&1 || true
        fi
        
        # Удалить только соответствующую запись метаданных (включая UUID v3).
        if [[ -n "$rule_comment" && -f "$CM_RULES_FILE" ]]; then
            local rule_uuid="${rule_comment##*:}"
            awk -F'|' -v uuid="$rule_uuid" 'NF < 7 || $7 != uuid' "$CM_RULES_FILE" > "${CM_RULES_FILE}.tmp" && mv "${CM_RULES_FILE}.tmp" "$CM_RULES_FILE"
        fi

        netfilter-persistent save > /dev/null 2>&1 || true
        echo -e "${GREEN}[OK] Правило удалено.${NC}"
    fi

    read -p "Нажмите Enter..."
}

# --- ПОЛНАЯ ОЧИСТКА (ТОЛЬКО CM_* ЦЕПОЧКИ) ---

flush_rules() {
    echo -e "\n${RED}!!! ВНИМАНИЕ !!!${NC}"
    echo "Удалены ТОЛЬКО правила COMP_MANIYA в цепочках CM_*"
    echo "Правила UFW, Docker, Fail2ban НЕ будут затронуты."
    read -p "Вы уверены? (y/n): " confirm
    if [[ "$confirm" != "y" ]]; then 
        return
    fi
    
    echo -e "${YELLOW}[*] Очистка правил COMP_MANIYA...${NC}"
    
    # Остановка всех socat сервисов
    for svc_file in /etc/systemd/system/socat-ipv6-*.service; do
        [[ -f "$svc_file" ]] || continue
        local svc_name=$(basename "$svc_file" .service)
        # Не удаляем совпавшие по имени сторонние systemd units.
        grep -Fq 'COMP_MANIYA-OWNER' "$svc_file" || continue
        local port=$(echo "$svc_name" | grep -oP '(?<=socat-ipv6-)\d+')
        local proto=$(echo "$svc_name" | sed 's/socat-ipv6-[0-9]*-//')
        
        systemctl stop "$svc_name" 2>/dev/null || true
        systemctl disable "$svc_name" > /dev/null 2>&1 || true
        iptables -D CM_INPUT -p "$proto" --dport "$port" -m comment --comment "COMP_MANIYA:socat:$svc_name" -j ACCEPT 2>/dev/null || true
        rm -f "$svc_file"
        
        # Удалить только UFW правило, помеченное как наше.
        if command -v ufw &> /dev/null && ufw status | grep -q "Status: active"; then
            ufw --force delete allow "$port"/"$proto" comment "COMP_MANIYA:socat:$svc_name" >/dev/null 2>&1 || true
        fi
    done
    systemctl daemon-reload

    # Очистка только CM_* цепочек (оставляем UFW/Docker)
    iptables -F CM_INPUT 2>/dev/null || true
    iptables -F CM_FORWARD 2>/dev/null || true
    iptables -t nat -F CM_DNAT_RULES 2>/dev/null || true
    iptables -t nat -F CM_SNAT_RULES 2>/dev/null || true
    
    # Удалить UFW правила, созданные этим скриптом
    if command -v ufw &> /dev/null && ufw status | grep -q "Status: active"; then
        while IFS='|' read -r proto in_port _ _ _ _ uuid; do
            [[ -z "$proto" || -z "$uuid" ]] && continue
            ufw --force delete allow "$in_port/$proto" comment "COMP_MANIYA:v3:$uuid" >/dev/null 2>&1 || true
        done < "$CM_RULES_FILE" 2>/dev/null
    fi
    
    # Очистить файл метаданных
    > "$CM_RULES_FILE"
    
    netfilter-persistent save > /dev/null 2>&1 || true

    echo -e "${GREEN}[OK] Правила COMP_MANIYA очищены.${NC}"
    echo -e "${CYAN}[i] Все остальные правила firewall сохранены.${NC}"
    read -p "Нажмите Enter..."
}

# --- ПРОВЕРКА СОЕДИНЕНИЯ ---

check_connection() {
    echo -e "${CYAN}--- Проверка соединения ---${NC}"

    while true; do
        read -p "Введите IP для проверки: " TEST_IP
        if validate_ipv4 "$TEST_IP" || validate_ipv6 "$TEST_IP"; then
            break
        fi
        echo -e "${RED}Ошибка: введите корректный IP адрес!${NC}"
    done

    while true; do
        read -p "Введите порт: " TEST_PORT
        if validate_port "$TEST_PORT"; then 
            break
        fi
        echo -e "${RED}Ошибка: введите корректный порт!${NC}"
    done

    while true; do
        read -p "Протокол (tcp/udp): " TEST_PROTO
        [[ "$TEST_PROTO" == "tcp" || "$TEST_PROTO" == "udp" ]] && break
        echo -e "${RED}Ошибка: только tcp или udp!${NC}"
    done

    echo ""
    echo -e "${YELLOW}[*] Проверка ping...${NC}"
    ping -c 2 "$TEST_IP" 2>/dev/null || echo "Ping не ответил"

    echo ""
    echo -e "${YELLOW}[*] Проверка порта...${NC}"

    if ! command -v nc >/dev/null 2>&1; then
        apt-get update -y >/dev/null 2>&1
        apt-get install -y netcat-openbsd >/dev/null 2>&1
    fi

    if [[ "$TEST_PROTO" == "tcp" ]]; then
        nc -zv "$TEST_IP" "$TEST_PORT" 2>&1 || echo "Соединение не удалось"
    else
        nc -zvu "$TEST_IP" "$TEST_PORT" 2>&1 || echo "UDP проверка не удалась"
    fi

    read -p "Нажмите Enter..."
}

# --- BACKUP ---

backup_rules_v3() {
    local backup_name="${1:-$(date +%Y%m%d-%H%M%S)}"
    [[ "$backup_name" =~ ^[A-Za-z0-9._-]+$ ]] || { log_error "Недопустимое имя backup"; return 1; }
    local backup_file="$BACKUP_DIR/compmaniya-backup-${backup_name}.tar.gz"
    local temp_dir=$(mktemp -d)
    [[ -n "$temp_dir" && -d "$temp_dir" ]] || { log_error "Не удалось создать каталог backup"; return 1; }
    
    log_info "Создание backup: $backup_name"
    
    # Проверяем, что сработала вся цепочка экспорта, включая iptables-save в pipeline.
    local nat_dump filter_dump
    nat_dump=$(iptables-save -t nat) || { rm -rf -- "$temp_dir"; log_error "Не удалось получить snapshot nat"; return 1; }
    filter_dump=$(iptables-save -t filter) || { rm -rf -- "$temp_dir"; log_error "Не удалось получить snapshot filter"; return 1; }
    {
        echo "# COMP_MANIYA v3.0 Backup"
        echo "# Created: $(date -R)"
        echo "# Hostname: $(hostname)"
        echo "# No UFW/Docker parent chains are included"
        echo ""
        
        # Экспортируем только собственные цепочки; parent chains / jumps не восстанавливаются.
        echo "*nat"
        printf '%s\n' "$nat_dump" | awk '/^:CM_/ || /^-A CM_/ { print }'
        echo "COMMIT"
        echo ""
        
        echo "*filter"
        printf '%s\n' "$filter_dump" | awk '/^:CM_/ || /^-A CM_/ { print }'
        echo "COMMIT"
        
    } > "$temp_dir/iptables.rules"
    
    # Метаданные; пустой snapshot nat/filter не создаёт архив
    [[ -f "$CM_RULES_FILE" ]] && cp "$CM_RULES_FILE" "$temp_dir/rules.metadata"
    if ! grep -q '^:CM_DNAT_RULES' "$temp_dir/iptables.rules" || ! grep -q '^:CM_INPUT' "$temp_dir/iptables.rules"; then
        rm -rf -- "$temp_dir"
        log_error "Snapshot iptables не содержит ожидаемых CM_* цепочек"
        return 1
    fi
    
    # Только созданные этой программой socat unit-файлы.
    for svc in /etc/systemd/system/socat-ipv6-*.service; do
        [[ -f "$svc" ]] || continue
        grep -Fq 'COMP_MANIYA-OWNER' "$svc" || continue
        cp "$svc" "$temp_dir/"
    done
    
    # Версия и метаинфо
    cat > "$temp_dir/backup_info.txt" <<EOF
VERSION=3.0
BACKUP_DATE=$(date +%s)
BACKUP_NAME=$backup_name
HOSTNAME=$(hostname)
KERNEL=$(uname -r)
EOF
    
    # Контрольные суммы — фиксированный список файлов, исключаем manifest от самого себя.
    (cd "$temp_dir" && find . -maxdepth 1 -type f ! -name manifest.sha256 -printf '%f\n' | sort | xargs -r sha256sum > manifest.sha256) || { rm -rf -- "$temp_dir"; log_error "Не удалось сформировать manifest"; return 1; }
    
    # Архивирование
    if ! tar czf "$backup_file" -C "$temp_dir" . 2>/dev/null; then
        rm -rf "$temp_dir"
        log_error "Ошибка создания архива"
        return 1
    fi
    
    rm -rf "$temp_dir"
    
    log_success "Backup создан: $backup_file"
    log_info "Размер: $(du -h "$backup_file" | cut -f1)"
    
    echo -e "${GREEN}[OK] Backup сохранён${NC}"
    [[ -t 0 ]] && { read -p "Нажмите Enter..."; }
    return 0
}

# Алиас для совместимости
backup_rules() {
    backup_rules_v3 "$@"
}

# --- RESTORE ---

validate_restore_state_set() {
    local value=$1
    shift
    [[ -n "$value" && $# -gt 0 ]] || return 1
    local -a items=()
    local -A seen=()
    local item
    IFS=, read -r -a items <<< "$value"
    ((${#items[@]} > 0 && ${#items[@]} == $#)) || return 1
    for item in "${items[@]}"; do
        [[ -n "$item" && -z "${seen[$item]:-}" ]] || return 1
        seen[$item]=1
    done
    for item in "$@"; do
        [[ -n "${seen[$item]:-}" ]] || return 1
    done
    return 0
}

validate_restore_rules() {
    local rules_file=$1
    [[ -s "$rules_file" ]] || return 1
    local line table= chain proto port orig_port source dest iface marker target_ip target_port ctstate state state_value jtarget i
    local -A declared=()
    local saw_nat=0 saw_filter=0 saw_nat_commit=0 saw_filter_commit=0
    while IFS= read -r line; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        case "$line" in
            \*nat) [[ $saw_nat -eq 0 && $saw_filter -eq 0 ]] || return 1; saw_nat=1; table=nat; continue ;;
            \*filter) [[ $saw_nat -eq 1 && $saw_filter -eq 0 && $saw_nat_commit -eq 1 ]] || return 1; saw_filter=1; table=filter; continue ;;
            'COMMIT')
                if [[ "$table" == nat ]]; then saw_nat_commit=1; else [[ "$table" == filter ]] || return 1; saw_filter_commit=1; fi
                table=; continue ;;
        esac
        [[ -n "$table" ]] || return 1
        if [[ "$line" =~ ^:([A-Za-z_][A-Za-z0-9_]*)[[:space:]]-[[:space:]]\[([0-9]+:[0-9]+)\]$ ]]; then
            chain=${BASH_REMATCH[1]}
            case "$table:$chain" in nat:CM_DNAT_RULES|nat:CM_SNAT_RULES|filter:CM_INPUT|filter:CM_FORWARD) ;; *) return 1 ;; esac
            [[ -z "${declared[$table:$chain]:-}" ]] || return 1
            declared[$table:$chain]=1
            continue
        fi
        [[ "$line" == "-A "* ]] || return 1
        read -r -a fields <<< "$line"
        [[ "${fields[0]}" == -A ]] || return 1
        chain=${fields[1]}
        case "$table:$chain" in nat:CM_DNAT_RULES|nat:CM_SNAT_RULES|filter:CM_INPUT|filter:CM_FORWARD) ;; *) return 1 ;; esac
        [[ -n "${declared[$table:$chain]:-}" ]] || return 1
        proto=; port=; orig_port=; source=; dest=; iface=; marker=; target_ip=; target_port=; ctstate=; state=; state_value=; jtarget=
        local -a unknown_tokens=()
        for ((i=2; i<${#fields[@]}; i++)); do
            case "${fields[i]}" in
                -p) ((i+=1)); proto=${fields[i]} ;;
                --dport) ((i+=1)); port=${fields[i]} ;;
                --sport) ((i+=1)); port=${fields[i]} ;;
                --ctorigdstport) ((i+=1)); orig_port=${fields[i]} ;;
                --ctstate) ((i+=1)); ctstate=${fields[i]} ;;
                --state) ((i+=1)); state=${fields[i]} ;;
                -s) ((i+=1)); source=${fields[i]%/32} ;;
                -d) ((i+=1)); dest=${fields[i]%/32} ;;
                -o) ((i+=1)); iface=${fields[i]} ;;
                --to-destination) ((i+=1)); target_ip=${fields[i]%:*}; target_port=${fields[i]##*:} ;;
                --comment)
                    ((i+=1))
                    local raw_marker=${fields[i]}
                    [[ "$raw_marker" == \"*\" ]] || return 1
                    marker=${raw_marker:1:${#raw_marker}-2}
                    [[ "$marker" != *\"* ]] || return 1 ;;
                -j) ((i+=1)); jtarget=${fields[i]} ;;
                -m) ((i+=1)); case "${fields[i]}" in comment|conntrack|state|tcp|udp) ;; *) unknown_tokens+=("${fields[i]}") ;; esac ;;
                *) unknown_tokens+=("${fields[i]}") ;;
            esac
        done
        ((${#unknown_tokens[@]} == 0)) || return 1
        [[ -n "$jtarget" ]] || return 1
        [[ "$proto" == tcp || "$proto" == udp ]] || return 1
        [[ "$port" =~ ^[0-9]+$ ]] || return 1
        if [[ -n "$state" && -z "$ctstate" ]] || [[ -z "$state" && -n "$ctstate" ]]; then
            state_value=${state:-$ctstate}
        fi
        case "$table:$chain:$marker" in
            filter:CM_INPUT:COMP_MANIYA:v3:*:input)
                [[ "$jtarget" == ACCEPT && -z "$ctstate" && -z "$state" && -z "$source" && -z "$dest" && -z "$iface" ]] || return 1
                validate_port "$port" || return 1 ;;
            nat:CM_DNAT_RULES:COMP_MANIYA:v3:*:dnat)
                [[ "$jtarget" == DNAT && -z "$source" && -z "$dest" && -z "$iface" ]] || return 1
                validate_port "$port" && validate_ipv4 "$target_ip" && validate_port "$target_port" || return 1 ;;
            filter:CM_FORWARD:COMP_MANIYA:v3:*:fwd:in)
                [[ "$jtarget" == ACCEPT && -z "$iface" && -z "$orig_port" ]] || return 1
                validate_restore_state_set "$state_value" NEW ESTABLISHED RELATED || return 1
                validate_ipv4 "$dest" && validate_port "$port" || return 1 ;;
            filter:CM_FORWARD:COMP_MANIYA:v3:*:fwd:out)
                [[ "$jtarget" == ACCEPT && -z "$iface" && -z "$orig_port" ]] || return 1
                validate_restore_state_set "$state_value" ESTABLISHED RELATED || return 1
                validate_ipv4 "$source" && validate_port "$port" || return 1 ;;
            nat:CM_SNAT_RULES:COMP_MANIYA:v3:*:masq)
                [[ "$jtarget" == MASQUERADE && "$state_value" == DNAT && -z "$source" && "$iface" =~ ^[a-zA-Z0-9_.:@-]+$ ]] || return 1
                validate_ipv4 "$dest" && validate_port "$port" && validate_port "$orig_port" || return 1 ;;
            filter:CM_FORWARD:COMP_MANIYA:v3:lock:*:drop)
                [[ "$jtarget" == DROP && "$state_value" == NEW && -z "$source" && -z "$iface" && -n "$orig_port" ]] || return 1
                validate_ipv4 "$dest" && validate_port "$port" && validate_port "$orig_port" || return 1 ;;
            filter:CM_FORWARD:COMP_MANIYA:v3:lock:*:allow)
                [[ "$jtarget" == ACCEPT && -z "$ctstate" && -z "$state" && -n "$orig_port" ]] || return 1
                validate_ipv4 "$dest" && validate_ipv4 "$source" && validate_port "$port" && validate_port "$orig_port" || return 1 ;;
            filter:CM_INPUT:COMP_MANIYA:socat:socat-ipv6-*)
                [[ "$marker" == *-tcp || "$marker" == *-udp ]] || return 1
                [[ "$jtarget" == ACCEPT && -z "$ctstate" && -z "$state" && -z "$source" && -z "$dest" && -z "$iface" ]] || return 1
                local socat_port=${marker#COMP_MANIYA:socat:socat-ipv6-}; socat_port=${socat_port%%-*}
                [[ "$port" == "$socat_port" ]] || return 1
                validate_port "$port" || return 1 ;;
            *) return 1 ;;
        esac
    done < "$rules_file"
    [[ $saw_nat_commit -eq 1 && $saw_filter_commit -eq 1 ]] || return 1
    for key in nat:CM_DNAT_RULES nat:CM_SNAT_RULES filter:CM_INPUT filter:CM_FORWARD; do
        [[ -n "${declared[$key]:-}" ]] || return 1
    done
    return 0
}

validate_restore_archive() {
    local archive=$1 member
    local -a members
    mapfile -t members < <(tar -tzf "$archive" 2>/dev/null) || return 1
    ((${#members[@]} > 0)) || return 1
    local -A seen_members=()
    for member in "${members[@]}"; do
        [[ "$member" == "./" || "$member" == "./iptables.rules" || "$member" == "./rules.metadata" || "$member" == "./backup_info.txt" || "$member" == "./manifest.sha256" || "$member" =~ ^\./socat-ipv6-[0-9]{1,5}-(tcp|udp)\.service$ ]] || return 1
        [[ -z "${seen_members[$member]:-}" ]] || return 1
        seen_members[$member]=1
    done
    local member_count=$(tar -tzf "$archive" 2>/dev/null | wc -l)
    [[ $member_count -le 32 ]] || return 1
    local total_size=$(tar -tvzf "$archive" 2>/dev/null | awk '{sum += $3} END {print sum+0}')
    [[ $total_size -le 10485760 ]] || return 1
    tar -tvzf "$archive" 2>/dev/null | awk 'substr($0,1,1) != "-" && substr($0,1,1) != "d" { exit 1 }' || return 1
    return 0
}

validate_socat_unit() {
    local unit_file=$1 description exec_line listener target_ip target_port unit_name desc_port desc_proto exec_proto
    local -a lines
    grep -Fq 'COMP_MANIYA-OWNER' "$unit_file" || return 1
    mapfile -t lines < "$unit_file"
    ((${#lines[@]} == 12)) || return 1
    [[ "${lines[0]}" == "[Unit]" && "${lines[2]}" == "After=network.target" && "${lines[3]}" == "" && "${lines[4]}" == "[Service]" && "${lines[5]}" == "Type=simple" && "${lines[7]}" == "Restart=always" && "${lines[8]}" == "RestartSec=5" && "${lines[9]}" == "" && "${lines[10]}" == "[Install]" && "${lines[11]}" == "WantedBy=multi-user.target" ]] || return 1
    description=${lines[1]}
    exec_line=${lines[6]}
    local description_re='^Description=COMP_MANIYA-OWNER socat IPv4->IPv6 forward port ([0-9]{1,5})/(tcp|udp) to \[[0-9a-fA-F:]+\]:[0-9]{1,5}$'
    [[ "$description" =~ $description_re ]] || return 1
    desc_port=${BASH_REMATCH[1]}; desc_proto=${BASH_REMATCH[2]}
    [[ "$exec_line" =~ ^ExecStart=socat\ (TCP4|UDP4)-LISTEN:([0-9]{1,5}),bind=0\.0\.0\.0,fork,reuseaddr\ (TCP6|UDP6):\[([0-9a-fA-F:]+)\]:([0-9]{1,5})$ ]] || return 1
    exec_proto=${BASH_REMATCH[1]}; listener=${BASH_REMATCH[2]}; target_ip=${BASH_REMATCH[4]}; target_port=${BASH_REMATCH[5]}
    unit_name=$(basename "$unit_file" .service)
    [[ "$unit_name" == "socat-ipv6-${desc_port}-${desc_proto}" && "$listener" == "$desc_port" ]] || return 1
    [[ "$exec_proto" == "TCP4" && "$desc_proto" == "tcp" || "$exec_proto" == "UDP4" && "$desc_proto" == "udp" ]] || return 1
    [[ "${BASH_REMATCH[3]}" == "TCP6" && "$desc_proto" == "tcp" || "${BASH_REMATCH[3]}" == "UDP6" && "$desc_proto" == "udp" ]] || return 1
    validate_port "$listener" && validate_ipv6 "$target_ip" && validate_port "$target_port"
}

restore_rules_v3() {
    local backup_file="${1:-}"
    
    # Если не указан, берём последний
    if [[ -z "$backup_file" ]]; then
        backup_file=$(find "$BACKUP_DIR" -name "compmaniya-backup-*.tar.gz" -type f \
            -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2)
    fi
    
    if [[ ! -f "$backup_file" ]]; then
        log_error "Backup не найден"
        read -p "Нажмите Enter..."
        return 1
    fi
    
    log_info "Восстановление из: $(basename "$backup_file")"
    if ! validate_restore_archive "$backup_file"; then
        log_error "Архив содержит недопустимые файлы или типы объектов"
        return 1
    fi
    [[ "$(basename "$backup_file")" =~ ^compmaniya-backup-[A-Za-z0-9._-]+\.tar\.gz$ ]] || { log_error "Недопустимое имя архива"; return 1; }
    if [[ -t 0 ]]; then
        echo -e "${YELLOW}Текущие правила будут заменены!${NC}"
        read -p "Продолжить? (y/n): " confirm
        [[ "$confirm" != "y" ]] && { log_info "Восстановление отменено"; return 0; }
    else
        log_info "Non-interactive режим: подтверждение принято"
    fi
    
    local temp_dir=$(mktemp -d)
    [[ -n "$temp_dir" && -d "$temp_dir" ]] || { log_error "Не удалось создать каталог распаковки"; return 1; }
    trap 'rm -rf -- "$temp_dir"' RETURN
    
    # Архив уже проверен на отсутствие путей traversal; извлекаем фиксированные regular files.
    if ! tar xzf "$backup_file" -C "$temp_dir" 2>/dev/null; then
        log_error "Ошибка распаковки backup"
        return 1
    fi
    
    # Манифест обязателен; проверка защищает от повреждения, но не удостоверяет автора архива.
    if [[ ! -f "$temp_dir/manifest.sha256" ]] || ! (cd "$temp_dir" && sha256sum -c manifest.sha256 --quiet 2>/dev/null); then
        log_error "Backup повреждён или не содержит корректного манифеста"
        return 1
    fi
    log_success "Проверка целостности: OK (манифест не является подписью источника)"

    if [[ ! -f "$temp_dir/iptables.rules" ]] || ! validate_restore_rules "$temp_dir/iptables.rules"; then
        log_error "Backup содержит недопустимые iptables правила"
        return 1
    fi
    for svc in "$temp_dir"/socat-ipv6-*.service; do
        [[ -f "$svc" ]] || continue
        if ! validate_socat_unit "$svc"; then
            log_error "Backup содержит неподдерживаемый systemd unit: $(basename "$svc")"
            return 1
        fi
    done
    if [[ -f "$temp_dir/rules.metadata" ]] && ! { local metadata_count=0; while IFS='|' read -r m_proto m_in m_out m_ip m_name m_time m_uuid extra; do
        [[ -z "$m_proto" ]] && continue
        ((metadata_count += 1))
        ((metadata_count <= 1000)) || return 1
        if [[ -z "$m_uuid" ]]; then
            [[ -z "$extra" && ( "$m_proto" == "tcp" || "$m_proto" == "udp" ) ]] && validate_port "$m_in" && validate_port "$m_out" && validate_ipv4 "$m_ip" && [[ "$m_name" != *'|'* && "$m_name" != *$'\n'* && ${#m_name} -le 128 && "$m_time" =~ ^[0-9]+$ ]] || return 1
        else
            [[ -z "$extra" && ( "$m_proto" == "tcp" || "$m_proto" == "udp" ) ]] && validate_port "$m_in" && validate_port "$m_out" && validate_ipv4 "$m_ip" && [[ "$m_name" != *'|'* && "$m_name" != *$'\n'* && ${#m_name} -le 128 && "$m_time" =~ ^[0-9]+$ && "$m_uuid" =~ ^[a-zA-Z0-9-]{8,64}$ ]] || return 1
        fi
    done < "$temp_dir/rules.metadata"; }; then
        log_error "Backup содержит недопустимые метаданные"
        return 1
    fi
    
    # Rollback helper uses the extracted safety backup, not mutable files at current paths.
    rollback_restore_state() {
        local backup_dir=$1 current_svc current_name unit old_svc
        iptables -F CM_INPUT 2>/dev/null || true
        iptables -F CM_FORWARD 2>/dev/null || true
        iptables -t nat -F CM_DNAT_RULES 2>/dev/null || true
        iptables -t nat -F CM_SNAT_RULES 2>/dev/null || true
        iptables-restore --noflush < "$backup_dir/iptables.rules" 2>/dev/null || log_error "Откат iptables не завершился"
        for current_svc in /etc/systemd/system/socat-ipv6-*.service; do
            [[ -f "$current_svc" ]] || continue
            grep -Fq 'COMP_MANIYA-OWNER' "$current_svc" || continue
            current_name=$(basename "$current_svc")
            if [[ ! -f "$backup_dir/$current_name" ]]; then
                unit=${current_name%.service}
                systemctl stop "$unit" 2>/dev/null || true
                systemctl disable "$unit" 2>/dev/null || true
                rm -f "$current_svc"
            fi
        done
        for old_svc in "$backup_dir"/socat-ipv6-*.service; do
            [[ -f "$old_svc" ]] || continue
            current_name=$(basename "$old_svc")
            install -m 0644 "$old_svc" "/etc/systemd/system/$current_name" || continue
        done
        systemctl daemon-reload
        for old_svc in "$backup_dir"/socat-ipv6-*.service; do
            [[ -f "$old_svc" ]] || continue
            unit=$(basename "$old_svc" .service)
            systemctl enable "$unit" >/dev/null 2>&1 || true
            systemctl restart "$unit" >/dev/null 2>&1 || log_error "Не удалось перезапустить $unit при откате"
        done
        netfilter-persistent save >/dev/null 2>&1 || true
    }

    # Refuse to overwrite third-party systemd units before touching firewall.
    for svc in "$temp_dir"/socat-ipv6-*.service; do
        [[ -f "$svc" ]] || continue
        local target_unit="/etc/systemd/system/$(basename "$svc")"
        if [[ -e "$target_unit" ]] && ! grep -Fq 'COMP_MANIYA-OWNER' "$target_unit"; then
            log_error "Целевой unit принадлежит другому компоненту: $(basename "$target_unit")"
            return 1
        fi
    done

    # Safety snapshot до изменений; ошибки остановят восстановление.
    log_info "Создание safety backup..."
    local safety_name="pre-restore-$(date +%Y%m%d-%H%M%S)"
    backup_rules_v3 "$safety_name" || { log_error "Не удалось создать safety backup"; return 1; }
    local safety_archive="$BACKUP_DIR/compmaniya-backup-${safety_name}.tar.gz"
    local rollback_dir=$(mktemp -d) || return 1
    trap 'rm -rf -- "$temp_dir" "$rollback_dir"' RETURN
    if ! tar xzf "$safety_archive" -C "$rollback_dir" 2>/dev/null; then
        log_error "Не удалось развернуть safety backup для отката"
        return 1
    fi
    local -a owned_units=()
    for current_svc in /etc/systemd/system/socat-ipv6-*.service; do
        [[ -f "$current_svc" ]] || continue
        grep -Fq 'COMP_MANIYA-OWNER' "$current_svc" || continue
        owned_units+=("$current_svc")
    done

    ensure_cm_chains || { log_error "Не удалось подготовить цепочки"; return 1; }
    iptables -F CM_INPUT && iptables -F CM_FORWARD && iptables -t nat -F CM_DNAT_RULES && iptables -t nat -F CM_SNAT_RULES || { log_error "Не удалось очистить COMP_MANIYA цепочки"; return 1; }

    if ! iptables-restore --noflush < "$temp_dir/iptables.rules" 2>/tmp/restore_error.log; then
        log_error "Ошибка восстановления iptables:"
        cat /tmp/restore_error.log
        rollback_restore_state "$rollback_dir"
        return 1
    fi

    # Установить все целевые units до удаления/остановки прежних.
    local -a new_units=()
    for svc in "$temp_dir"/socat-ipv6-*.service; do
        [[ -f "$svc" ]] || continue
        local svc_name=$(basename "$svc") unit=${svc_name%.service}
        if ! install -m 0644 "$svc" "/etc/systemd/system/$svc_name"; then
            log_error "Не удалось установить $svc_name; выполняю откат"
            rollback_restore_state "$rollback_dir"
            return 1
        fi
        new_units+=("$unit")
    done
    systemctl daemon-reload
    for unit in "${new_units[@]}"; do
        systemctl enable "$unit" >/dev/null 2>&1 && systemctl restart "$unit" || {
            log_error "Не удалось активировать $unit; выполняю откат"
            rollback_restore_state "$rollback_dir"
            return 1
        }
    done
    for current_svc in "${owned_units[@]}"; do
        local current_name=$(basename "$current_svc") unit=${current_name%.service}
        if [[ ! -f "$temp_dir/$current_name" ]]; then systemctl stop "$unit" 2>/dev/null || true; systemctl disable "$unit" 2>/dev/null || true; rm -f "$current_svc"; fi
    done
    systemctl daemon-reload
    
    # Восстановление метаданных
    if [[ -f "$temp_dir/rules.metadata" ]]; then
        if ! cp "$temp_dir/rules.metadata" "$CM_RULES_FILE"; then
            log_error "Не удалось восстановить метаданные; выполняю откат"
            rollback_restore_state "$rollback_dir"
            return 1
        fi
        log_success "Метаданные восстановлены"
    else
        : > "$CM_RULES_FILE"
    fi
    
    netfilter-persistent save >/dev/null 2>&1 || true
    
    log_success "Restore завершён успешно"
    [[ -t 0 ]] && { read -p "Нажмите Enter..."; }
    return 0
}

# Алиас для совместимости
restore_rules() {
    restore_rules_v3 "$@"
}

# --- ПОЛНОЕ УДАЛЕНИЕ ---

uninstall_script() {
    clear
    cat <<'EOF'
╔══════════════════════════════════════════════════════════╗
║          ПОЛНОЕ УДАЛЕНИЕ COMP_MANIYA v3.0                ║
╚══════════════════════════════════════════════════════════╝

⚠️  ВНИМАНИЕ: Будет удалено:
  • Все правила iptables COMP_MANIYA
  • Все socat сервисы (IPv4→IPv6)
  • UFW правила (созданные скриптом)
  • Системные файлы и конфигурация

✅ НЕ затрагивается:
  • Правила UFW/Docker/Fail2ban
  • Другие iptables правила
  • Настройки сети

EOF

    read -p "Введите 'YES' для подтверждения: " confirm
    [[ "$(echo "$confirm" | tr '[:upper:]' '[:lower:]')" != "yes" ]] && {
        log_info "Удаление отменено"
        return 0
    }
    
    # Финальный backup
    log_warn "Создание финального backup..."
    backup_rules_v3 "pre-uninstall-$(date +%Y%m%d-%H%M%S)" || true
    
    # Шаг 1/7: Socat сервисы
    log_info "[1/7] Остановка socat сервисов..."
    for svc in /etc/systemd/system/socat-ipv6-*.service; do
        [[ ! -f "$svc" ]] && continue
        grep -Fq 'COMP_MANIYA-OWNER' "$svc" || continue
        local svc_name=$(basename "$svc" .service)
        systemctl stop "$svc_name" 2>/dev/null || true
        systemctl disable "$svc_name" 2>/dev/null || true
        local svc_port=$(echo "$svc_name" | grep -oP '(?<=socat-ipv6-)\d+')
        local svc_proto=$(echo "$svc_name" | sed 's/socat-ipv6-[0-9]*-//')
        iptables -D CM_INPUT -p "$svc_proto" --dport "$svc_port" -m comment --comment "COMP_MANIYA:socat:$svc_name" -j ACCEPT 2>/dev/null || true
        if command -v ufw &>/dev/null; then ufw --force delete allow "$svc_port/$svc_proto" comment "COMP_MANIYA:socat:$svc_name" >/dev/null 2>&1 || true; fi
        rm -f "$svc"
        log_info "  ✓ $svc_name удалён"
    done
    systemctl daemon-reload
    
    # Шаг 2/7: UFW правила
    log_info "[2/7] Удаление UFW правил..."
    if command -v ufw &>/dev/null && [[ -f "$CM_RULES_FILE" ]]; then
        while IFS='|' read -r proto in_port _ _ _ _ uuid; do
            [[ -z "$proto" || -z "$uuid" ]] && continue
            ufw --force delete allow "$in_port/$proto" comment "COMP_MANIYA:v3:$uuid" >/dev/null 2>&1 || true
        done < "$CM_RULES_FILE"
    fi
    
    # Маркированные filter/nat rules удалятся адресно при очистке собственных цепочек ниже.
    log_info "[3/7] COMP_MANIYA правила будут очищены только из CM_* цепочек"

    # Удаляем только переходы с точным маркером COMP_MANIYA.
    log_info "[4/7] Удаление собственных переходов..."
    for entry in "filter:INPUT:CM_INPUT" "filter:FORWARD:CM_FORWARD" "nat:PREROUTING:CM_DNAT_RULES" "nat:POSTROUTING:CM_SNAT_RULES"; do
        local table=${entry%%:*} remainder=${entry#*:} parent=${remainder%%:*} child=${remainder##*:}
        local jump_marker="COMP_MANIYA:v3:jump:$child"
        while iptables -t "$table" -C "$parent" -m comment --comment "$jump_marker" -j "$child" 2>/dev/null; do
            iptables -t "$table" -D "$parent" -m comment --comment "$jump_marker" -j "$child" 2>/dev/null || break
        done
    done
    
    # Шаг 5/7: Удаление CM_* цепочек
    log_info "[5/7] Удаление CM_* цепочек..."
    iptables -F CM_INPUT 2>/dev/null || true
    iptables -F CM_FORWARD 2>/dev/null || true
    iptables -t nat -F CM_DNAT_RULES 2>/dev/null || true
    iptables -t nat -F CM_SNAT_RULES 2>/dev/null || true
    if [[ -f "$CM_RULES_FILE" ]]; then
        while IFS='|' read -r proto in_port _ _ _ _ uuid; do
            [[ -z "$proto" || -z "$uuid" ]] && continue
            if command -v ufw &>/dev/null; then ufw --force delete allow "$in_port/$proto" comment "COMP_MANIYA:v3:$uuid" >/dev/null 2>&1 || true; fi
        done < "$CM_RULES_FILE"
    fi
    
    iptables -X CM_INPUT 2>/dev/null || true
    iptables -X CM_FORWARD 2>/dev/null || true
    iptables -t nat -X CM_DNAT_RULES 2>/dev/null || true
    iptables -t nat -X CM_SNAT_RULES 2>/dev/null || true
    
    # Шаг 6/7: sysctl конфигурация и восстановление предыдущих значений.
    log_info "[6/7] Удаление sysctl конфигурации..."
    if [[ -f "$CM_STATE_DIR/sysctl.previous" ]]; then
        IFS='|' read -r old_forward old_qdisc old_congestion < "$CM_STATE_DIR/sysctl.previous"
        if [[ "$old_forward" =~ ^[01]$ && "$old_qdisc" =~ ^[A-Za-z0-9_-]+$ && "$old_congestion" =~ ^[A-Za-z0-9_-]+$ ]]; then
            printf 'net.ipv4.ip_forward=%s\nnet.core.default_qdisc=%s\nnet.ipv4.tcp_congestion_control=%s\n' "$old_forward" "$old_qdisc" "$old_congestion" > "$CM_SYSCTL_FILE"
            sysctl -p "$CM_SYSCTL_FILE" >/dev/null 2>&1 || true
        fi
    fi
    rm -f "$CM_SYSCTL_FILE"
    
    # Шаг 7/7: Файлы
    log_info "[7/7] Удаление файлов..."
    rm -f /usr/local/bin/compmaniya
    rm -rf "$CM_STATE_DIR"
    rm -f "$CM_RULES_FILE"
    rm -rf "/var/log/comp_maniya"
    
    # Backup файлы (опционально)
    local backup_count=$(find "$BACKUP_DIR" -name "compmaniya-backup-*.tar.gz" 2>/dev/null | wc -l)
    if [[ $backup_count -gt 0 ]]; then
        echo ""
        log_info "Найдено $backup_count backup файлов"
        read -p "Удалить все backup файлы? (y/n): " del_backups
        if [[ "$del_backups" == "y" ]]; then
            rm -f "$BACKUP_DIR"/compmaniya-backup-*.tar.gz
            log_success "Backup файлы удалены"
        else
            log_info "Backup файлы сохранены в $BACKUP_DIR"
        fi
    fi
    
    # Финальное сохранение
    netfilter-persistent save >/dev/null 2>&1 || true
    sysctl --system >/dev/null 2>&1 || true
    
    echo ""
    log_success "════════════════════════════════════════════════"
    log_success "  COMP_MANIYA v3.0 полностью удалён"
    log_success "════════════════════════════════════════════════"
    log_info "• Правила UFW/Docker/Fail2ban сохранены"
    log_info "• Система возвращена в исходное состояние"
    echo ""
    
    exit 0
}

# --- МОНИТОРИНГ VPS ---

system_status() {
    echo -e "${CYAN}╔══════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║         МОНИТОРИНГ VPS               ║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════╝${NC}"
    echo ""

    echo -e "${YELLOW}CPU LOAD:${NC}"
    uptime
    echo ""

    echo -e "${YELLOW}RAM:${NC}"
    free -h
    echo ""

    echo -e "${YELLOW}DISK:${NC}"
    df -h /
    echo ""

    echo -e "${YELLOW}NETWORK:${NC}"
    ss -s
    echo ""

    read -p "Нажмите Enter..."
}

# --- СЧЁТЧИК ТРАФИКА ---

port_traffic_stats() {
    echo -e "${CYAN}╔════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║               ТРАФИК ПО ПРАВИЛАМ KASKAD                  ║${NC}"
    echo -e "${CYAN}╚════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    printf "%-8s %-8s %-22s %-12s %-12s\n" "PORT" "PROTO" "DESTINATION" "PACKETS" "TRAFFIC"
    echo "---------------------------------------------------------------------"

    # IPv4 из iptables
    iptables -t nat -L CM_DNAT_RULES -v -n 2>/dev/null | grep DNAT | while read -r line; do
        PACKETS=$(echo "$line" | awk '{print $1}')
        BYTES=$(echo "$line" | awk '{print $2}')
        PROTO=$(echo "$line" | awk '{print $4}')
        PORT=$(echo "$line" | grep -oP 'dpt:\K\d+')
        DEST=$(echo "$line" | grep -oP 'to:\K[\d\.:]+')

        if [[ -n "$PORT" ]]; then
            TRAFFIC=$(numfmt --to=iec --suffix=B "$BYTES" 2>/dev/null || echo "${BYTES}B")

            printf "%-8s %-8s %-22s %-12s %-12s\n" \
                "$PORT" "$PROTO" "$DEST" "$PACKETS" "$TRAFFIC"
        fi
    done

    # IPv6 из socat сервисов
    for svc_file in /etc/systemd/system/socat-ipv6-*.service; do
        if [[ ! -f "$svc_file" ]]; then
            continue
        fi
        
        # Парсим имя сервиса: socat-ipv6-PORT-PROTO.service
        svc_name=$(basename "$svc_file" .service)
        IN_PORT=$(echo "$svc_name" | sed 's/socat-ipv6-\([0-9]*\)-.*/\1/')
        PROTO=$(echo "$svc_name" | sed 's/.*-\(tcp\|udp\)$/\1/')
        
        # Получаем адрес IPv6 из ExecStart строки
        # Ищем IPv6:[<address>]:port в строке ExecStart
        EXEC_LINE=$(grep "^ExecStart=" "$svc_file")
        if [[ $PROTO == "tcp" ]]; then
            DEST=$(echo "$EXEC_LINE" | grep -oP 'TCP6:\K\[[0-9a-f:]+\]:[0-9]+')
        else
            DEST=$(echo "$EXEC_LINE" | grep -oP 'UDP6:\K\[[0-9a-f:]+\]:[0-9]+')
        fi
        
        # Проверяем, запущен ли сервис и работает ли он
        if systemctl is-active --quiet "socat-ipv6-${IN_PORT}-${PROTO}.service" 2>/dev/null; then
            STATUS="active"
            # Получаем количество процессов socat для этого порта
            CONNECTIONS=$(pgrep -f "socat TCP4-LISTEN:${IN_PORT}|socat UDP4-LISTEN:${IN_PORT}" 2>/dev/null | wc -l)
        else
            STATUS="inactive"
            CONNECTIONS=0
        fi
        
        if [[ -n "$IN_PORT" && -n "$PROTO" && -n "$DEST" ]]; then
            printf "%-8s %-8s %-22s %-12s %-12s\n" \
                "$IN_PORT" "$PROTO" "$DEST" "$CONNECTIONS" "$STATUS"
        fi
    done

    echo ""
    read -p "Нажмите Enter..."
}

# --- ОГРАНИЧЕНИЕ ПО IP (ИСПРАВЛЕННО) ---

lock_port_to_ip() {
    echo -e "${CYAN}--- Ограничение доступа по IP ---${NC}"
    echo -e "${WHITE}Это правило используется для ограничения доступа к перенаправленному порту.${NC}\n"

    read -p "Введите IP клиента: " CLIENT_IP
    if ! validate_ipv4 "$CLIENT_IP"; then
        echo -e "${RED}Ошибка: некорректный IP${NC}"
        read -p "Нажмите Enter..."
        return
    fi

    read -p "Введите входящий порт (на этом сервере): " IN_PORT
    if ! validate_port "$IN_PORT"; then
        echo -e "${RED}Ошибка: некорректный порт${NC}"
        read -p "Нажмите Enter..."
        return
    fi

    read -p "Введите исходящий порт (целевой сервер): " OUT_PORT
    if ! validate_port "$OUT_PORT"; then
        echo -e "${RED}Ошибка: некорректный порт${NC}"
        read -p "Нажмите Enter..."
        return
    fi

    read -p "Введите IP целевого сервера: " TARGET_IP
    if ! validate_ipv4 "$TARGET_IP"; then
        echo -e "${RED}Ошибка: некорректный IP${NC}"
        read -p "Нажмите Enter..."
        return
    fi

    read -p "Протокол (tcp/udp): " PROTO
    if [[ "$PROTO" != "tcp" && "$PROTO" != "udp" ]]; then
        echo -e "${RED}Ошибка: только tcp или udp${NC}"
        read -p "Нажмите Enter..."
        return
    fi

    # Ограничиваем только конкретный DNAT поток по исходному входному порту.
    echo -e "${YELLOW}[*] Добавление правила...${NC}"

    # Ищем собственное DNAT правило по точному маркеру, а не по частичной спецификации.
    local dnat_spec=$(iptables -t nat -S CM_DNAT_RULES 2>/dev/null | grep -F -- "--dport $IN_PORT " | grep -F -- "--to-destination $TARGET_IP:$OUT_PORT" | grep -F -- '-m comment --comment "COMP_MANIYA:v3:' | head -1)
    if [[ -z "$dnat_spec" ]]; then
        echo -e "${RED}[ERROR] Совпадающее маркированное правило COMP_MANIYA не найдено${NC}"
        read -p "Нажмите Enter..."
        return
    fi
    local lock_id="$(generate_uuid)"
    local lock_marker="COMP_MANIYA:v3:lock:${lock_id}"
    if ! iptables -I CM_FORWARD 1 -p "$PROTO" -d "$TARGET_IP" --dport "$OUT_PORT" \
        -m conntrack --ctstate NEW --ctorigdstport "$IN_PORT" -m comment --comment "$lock_marker:drop" -j DROP; then
        echo -e "${RED}[ERROR] Ошибка при добавлении блокирующего правила${NC}"
        read -p "Нажмите Enter..."
        return
    fi
    if ! iptables -I CM_FORWARD 1 -p "$PROTO" -d "$TARGET_IP" -s "$CLIENT_IP" \
        --dport "$OUT_PORT" -m conntrack --ctorigdstport "$IN_PORT" -m comment --comment "$lock_marker:allow" -j ACCEPT; then
        echo -e "${RED}[ERROR] Ошибка при добавлении разрешающего правила${NC}"
        iptables -D CM_FORWARD -p "$PROTO" -d "$TARGET_IP" --dport "$OUT_PORT" \
            -m conntrack --ctorigdstport "$IN_PORT" -m comment --comment "$lock_marker:drop" -j DROP 2>/dev/null || true
        read -p "Нажмите Enter..."
        return
    fi

    netfilter-persistent save > /dev/null 2>&1 || true

    echo -e "${GREEN}[OK] Доступ разрешён только для ${CLIENT_IP}${NC}"
    echo -e "Целевой адрес: ${TARGET_IP}:${OUT_PORT}/${PROTO}"

    read -p "Нажмите Enter..."
}

# --- LIVE ПОДКЛЮЧЕНИЯ ---

live_connections() {
    echo -e "${CYAN}╔══════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║          LIVE ПОДКЛЮЧЕНИЯ            ║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════╝${NC}"
    echo ""

    ss -tunp | head -30

    echo ""
    read -p "Нажмите Enter..."
}

# --- МЕНЮ ---

show_menu() {
    while true; do
        echo -e "${MAGENTA}"
        echo "******************************************************"
        echo "           COMP_MANIYA KASKAD PRO v${CM_VERSION}"
        echo "   YouTube: https://www.youtube.com/@comp_maniya"
        echo "   Telegram: https://t.me/computerchik"
        echo "******************************************************"
        echo -e "${NC}"

        echo -e "${GREEN}💰 Поддержать канал:${NC} https://pay.cloudtips.ru/p/4a618628"
        echo -e "------------------------------------------------------"
        echo ""
        echo -e "1) Настроить ${CYAN}AmneziaWG / WireGuard${NC} (UDP)"
        echo -e "2) Настроить ${CYAN}VLESS / XRay${NC} (TCP)"
        echo -e "3) Настроить ${CYAN}TProxy / MTProto${NC} (TCP)"
        echo -e "4) 🛠 Создать ${YELLOW}Кастомное правило${NC}"
        echo -e "5) Посмотреть активные правила"
        echo -e "6) ${RED}Удалить одно правило${NC}"
        echo -e "7) ${RED}Сбросить ВСЕ правила COMP_MANIYA${NC}"
        echo -e "8) ${YELLOW}Показать PROMO${NC}"
        echo -e "9) ${MAGENTA}📚 ИНСТРУКЦИЯ${NC}"
        echo -e "10) Проверить соединение"
        echo -e "11) Создать backup"
        echo -e "12) Восстановить backup"
        echo -e "13) ${RED}Удалить скрипт полностью${NC}"
        echo -e "14) Мониторинг VPS"
         echo -e "15) Трафик по портам"
         echo -e "16) Ограничить доступ по IP"
         echo -e "17) Live подключения"
         echo -e "18) ${BLUE}📖 Справка${NC}"
         echo -e "0) Выход"
         echo -e "------------------------------------------------------"

         read -p "Ваш выбор: " choice

         case $choice in
             1) configure_rule_auto_detect "udp" "AmneziaWG / WireGuard" "standard" ;;
             2) configure_rule_auto_detect "tcp" "VLESS / XRay" "standard" ;;
             3) configure_rule_auto_detect "tcp" "TProxy / MTProto" "different_ports" ;;
             4) configure_custom_rule ;;
             5) list_active_rules ;;
             6) delete_single_rule ;;
             7) flush_rules ;;
             8) show_promo ;;
             9) show_instructions ;;
             10) check_connection ;;
             11) backup_rules ;;
             12) restore_rules ;;
             13) uninstall_script ;;
             14) system_status ;;
             15) port_traffic_stats ;;
             16) lock_port_to_ip ;;
             17) live_connections ;;
             18) show_help ;;
             0) clear; exit 0 ;;

            *) echo -e "${RED}Неверный выбор${NC}"; read -p "Нажмите Enter..." ;;
        esac
    done
}

# --- ЗАПУСК ---

# Обработка параметров командной строки
case "${1:-}" in
    --version|-v)
        echo "COMP_MANIYA FULL KASKAD PRO"
        echo "Version: $CM_VERSION"
        echo "Status: Beta Testing"
        echo ""
        echo "Для справки: compmaniya --help"
        exit 0
        ;;
    --help|-h)
        echo "COMP_MANIYA FULL KASKAD PRO v${CM_VERSION}"
        echo ""
        echo "Использование: compmaniya [ОПЦИЯ]"
        echo ""
        echo "Опции:"
        echo "  (без опций)      Открыть интерактивное меню"
        echo "  --version, -v    Показать версию"
        echo "  --help, -h       Показать эту справку"
        echo "  --status         Статус текущих правил"
        echo "  --list-rules     Список активных правил"
        echo "  --backup         Создать backup"
        echo "  --restore [FILE] Восстановить из указанного backup (или последнего)"
        echo ""
        echo "Примеры:"
        echo "  compmaniya                  # Открыть меню"
        echo "  compmaniya --version        # Показать версию"
        echo "  compmaniya --status         # Показать статус"
        echo "  compmaniya --list-rules     # Список правил"
        echo ""
        echo "Для получения справки внутри меню выберите опцию 18 (Help)"
        echo ""
        echo "Поддержка:"
        echo "  📧 Telegram: https://t.me/computerchik"
        echo "  📺 YouTube:  https://www.youtube.com/@comp_maniya"
        echo "  💰 Донат:    https://pay.cloudtips.ru/p/4a618628"
        exit 0
        ;;
    --status)
        echo -e "${CYAN}╔════════════════════════════════════════╗${NC}"
        echo -e "${CYAN}║     СТАТУС COMP_MANIYA v${CM_VERSION}       ║${NC}"
        echo -e "${CYAN}╚════════════════════════════════════════╝${NC}"
        echo ""
        echo -e "${YELLOW}Версия:${NC} ${CM_VERSION}"
        echo -e "${YELLOW}Дата релиза:${NC} 2026-11-02"
        echo -e "${YELLOW}Статус:${NC} Beta Testing"
        echo ""
        echo -e "${CYAN}Активные CM_* цепочки:${NC}"
        if iptables -L CM_INPUT -n >/dev/null 2>&1; then echo "[✓] CM_INPUT существует"; else echo "[✗] CM_INPUT не найдена"; fi
        if iptables -L CM_FORWARD -n >/dev/null 2>&1; then echo "[✓] CM_FORWARD существует"; else echo "[✗] CM_FORWARD не найдена"; fi
        if iptables -t nat -L CM_DNAT_RULES -n >/dev/null 2>&1; then echo "[✓] CM_DNAT_RULES существует"; else echo "[✗] CM_DNAT_RULES не найдена"; fi
        if iptables -t nat -L CM_SNAT_RULES -n >/dev/null 2>&1; then echo "[✓] CM_SNAT_RULES существует"; else echo "[✗] CM_SNAT_RULES не найдена"; fi
        echo ""
        echo -e "${CYAN}Socat сервисы (IPv4→IPv6):${NC}"
        systemctl list-units --all "*socat-ipv6*" --no-pager 2>/dev/null | grep socat | wc -l | xargs -I {} echo "[·] Найдено {} сервисов"
        echo ""
        echo -e "${CYAN}Backup файлы:${NC}"
        ls -lh /root/compmaniya-backup-*.tar.gz 2>/dev/null | wc -l | xargs -I {} echo "[·] Найдено {} backup'ов"
        echo ""
        exit 0
        ;;
    --list-rules)
        check_root
        prepare_system || exit 1
        list_active_rules
        exit 0
        ;;
    --backup)
        check_root
        prepare_system || exit 1
        backup_rules
        exit 0
        ;;
    --restore)
        check_root
        [[ $# -le 2 ]] || { echo "Использование: compmaniya --restore [FILE]" >&2; exit 2; }
        prepare_system || exit 1
        restore_rules "${2:-}"
        exit $?
        ;;
    "")
        # Обычный запуск без параметров
        ;;
    *)
        echo -e "${RED}[ERROR] Неизвестная опция: $1${NC}"
        echo "Для справки используйте: compmaniya --help"
        exit 1
        ;;
esac

# Основной запуск
check_root
prepare_system || exit 1
show_menu
