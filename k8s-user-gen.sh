#!/bin/bash
set -euo pipefail

# ============================================
# Генератор kubeconfig для пользователей K8s
# ============================================

CONFIG_FILE="/etc/kubernetes/k8s-user-gen.conf"
RENEW=false
EXPIRY_DAYS=""
NAMESPACE=""
USERNAME=""
ROLE=""

# --- Парсинг аргументов ---
usage() {
    cat <<EOF
Usage: $(basename "$0") -u <username> -r <clusterrole> [options]

Options:
  -u, --user        Имя пользователя (обязательно)
  -r, --role        Имя существующего ClusterRole (обязательно)
  -n, --namespace   Namespace по умолчанию для context (переопределяет конфиг)
  -e, --expiry      Срок действия сертификата в днях (переопределяет конфиг)
  -c, --config      Путь к конфигурационному файлу скрипта
      --renew       Пересоздать сертификат и kubeconfig (старое архивируется)
  -h, --help        Справка

Examples:
  $(basename "$0") -u ivanov -r view
  $(basename "$0") -u petrov -r edit -n production -e 90
  $(basename "$0") -u sidorov -r cluster-admin --renew
EOF
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -u|--user)      USERNAME="$2"; shift 2 ;;
        -r|--role)      ROLE="$2"; shift 2 ;;
        -n|--namespace) NAMESPACE="$2"; shift 2 ;;
        -e|--expiry)    EXPIRY_DAYS="$2"; shift 2 ;;
        -c|--config)    CONFIG_FILE="$2"; shift 2 ;;
        --renew)        RENEW=true; shift ;;
        -h|--help)      usage ;;
        *) echo "Неизвестный параметр: $1" >&2; usage ;;
    esac
done

# --- Загрузка конфига ---
if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: Конфигурационный файл не найден: $CONFIG_FILE" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "$CONFIG_FILE"

# --- Валидация обязательных параметров ---
if [[ -z "$USERNAME" || -z "$ROLE" ]]; then
    echo "ERROR: Необходимо указать --user и --role" >&2
    usage
fi

# Применяем дефолты из конфига
NAMESPACE="${NAMESPACE:-$DEFAULT_NAMESPACE}"
EXPIRY_DAYS="${EXPIRY_DAYS:-$DEFAULT_EXPIRY_DAYS}"

# --- Проверка зависимостей ---
for cmd in kubectl openssl base64; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "ERROR: Команда '$cmd' не найдена в PATH" >&2
        exit 1
    fi
done

# --- Проверка доступа к CA ---
if [[ ! -r "$K8S_CA_CERT" ]]; then
    echo "ERROR: Нет доступа к CA cert: $K8S_CA_CERT" >&2
    exit 1
fi
if [[ ! -r "$K8S_CA_KEY" ]]; then
    echo "ERROR: Нет доступа к CA key: $K8S_CA_KEY" >&2
    exit 1
fi

# --- Проверка ClusterRole ---
if ! kubectl get clusterrole "$ROLE" &>/dev/null; then
    echo "ERROR: ClusterRole '$ROLE' не существует в кластере" >&2
    exit 1
fi

# --- Подготовка директорий пользователя ---
USER_DIR="$OUTPUT_DIR/$USERNAME"
ARCHIVE_DIR="$USER_DIR/archive"

mkdir -p "$USER_DIR" "$ARCHIVE_DIR"

USER_KEY="$USER_DIR/$USERNAME.key"
USER_CSR="$USER_DIR/$USERNAME.csr"
USER_CRT="$USER_DIR/$USERNAME.crt"
OUTPUT_FILE="$USER_DIR/$USERNAME.kubeconfig"

# --- Режим RENEW: архивирование старых файлов ---
if [[ "$RENEW" == true ]]; then
    TIMESTAMP=$(date +%Y%m%d_%H%M%S)
    
    if [[ -f "$OUTPUT_FILE" ]]; then
        ARCHIVE_NAME="$ARCHIVE_DIR/${USERNAME}_${TIMESTAMP}.kubeconfig"
        echo "[*] Архивирую старый kubeconfig → $ARCHIVE_NAME"
        cp -a "$OUTPUT_FILE" "$ARCHIVE_NAME"
    fi
    
    if [[ -f "$USER_KEY" ]]; then
        ARCHIVE_KEY="$ARCHIVE_DIR/${USERNAME}_${TIMESTAMP}.key"
        echo "[*] Архивирую старый ключ → $ARCHIVE_KEY"
        cp -a "$USER_KEY" "$ARCHIVE_KEY"
    fi
    
    if [[ -f "$USER_CRT" ]]; then
        ARCHIVE_CRT="$ARCHIVE_DIR/${USERNAME}_${TIMESTAMP}.crt"
        echo "[*] Архивирую старый сертификат → $ARCHIVE_CRT"
        cp -a "$USER_CRT" "$ARCHIVE_CRT"
    fi

    # Удаляем старый binding
    OLD_BINDING="${USERNAME}-binding"
    if kubectl get clusterrolebinding "$OLD_BINDING" &>/dev/null; then
        echo "[*] Удаляю старый ClusterRoleBinding: $OLD_BINDING"
        kubectl delete clusterrolebinding "$OLD_BINDING" --ignore-not-found=true
    fi
    
    echo "[*] Очищаю старые файлы пользователя..."
    rm -f "$USER_KEY" "$USER_CSR" "$USER_CRT" "$OUTPUT_FILE"
fi

# --- Получение endpoint API-сервера из текущего контекста ---
echo "[*] Определяю endpoint API-сервера..."
API_SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
if [[ -z "$API_SERVER" ]]; then
    echo "ERROR: Не удалось определить API endpoint из текущего kubectl контекста" >&2
    exit 1
fi
echo "    API Server: $API_SERVER"

# --- Генерация ключевой пары и сертификата (в USER_DIR) ---
echo "[*] Генерирую приватный ключ: $USER_KEY"
openssl genrsa -out "$USER_KEY" 2048 &>/dev/null

echo "[*] Создаю CSR (CN=$USERNAME, O=k8s-users)..."
openssl req -new -key "$USER_KEY" -out "$USER_CSR" -subj "/CN=$USERNAME/O=k8s-users" &>/dev/null

echo "[*] Подписываю сертификат CA Kubernetes (срок: $EXPIRY_DAYS дн.)..."
openssl x509 -req -in "$USER_CSR" -CA "$K8S_CA_CERT" -CAkey "$K8S_CA_KEY" \
    -CAcreateserial -out "$USER_CRT" -days "$EXPIRY_DAYS" -sha256 &>/dev/null

# --- RBAC: ClusterRoleBinding ---
BINDING_NAME="${USERNAME}-binding"
echo "[*] Создаю/обновляю ClusterRoleBinding: $BINDING_NAME"

cat <<EOF | kubectl apply -f -
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: ${BINDING_NAME}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: ${ROLE}
subjects:
- apiGroup: rbac.authorization.k8s.io
  kind: User
  name: ${USERNAME}
EOF

# --- Сборка kubeconfig ---
echo "[*] Собираю kubeconfig: $OUTPUT_FILE"

export KUBECONFIG="$OUTPUT_FILE"

kubectl config set-cluster kubernetes \
    --certificate-authority="$K8S_CA_CERT" \
    --embed-certs=true \
    --server="$API_SERVER" &>/dev/null

kubectl config set-credentials "$USERNAME" \
    --client-certificate="$USER_CRT" \
    --client-key="$USER_KEY" \
    --embed-certs=true &>/dev/null

kubectl config set-context "${USERNAME}@kubernetes" \
    --cluster=kubernetes \
    --namespace="$NAMESPACE" \
    --user="$USERNAME" &>/dev/null

kubectl config use-context "${USERNAME}@kubernetes" &>/dev/null

unset KUBECONFIG

# --- Права доступа ---
chmod 600 "$OUTPUT_FILE"
chmod 600 "$USER_KEY"
chmod 644 "$USER_CRT"

# --- Очистка CSR (временный файл) ---
rm -f "$USER_CSR"

# --- Проверка ---
echo "[*] Проверяю доступность кластера через новый конфиг..."
if kubectl --kubeconfig="$OUTPUT_FILE" auth can-i --list &>/dev/null; then
    echo "[OK] Конфиг успешно создан и протестирован"
else
    echo "[WARN] Конфиг создан, но тестовое подключение не удалось. Проверьте API-сервер." >&2
fi

# --- Итоговая информация ---
echo ""
echo "=== Результат ==="
echo "Пользователь:   $USERNAME"
echo "Роль:           $ROLE"
echo "Namespace:      $NAMESPACE"
echo "Срок действия:  $EXPIRY_Dней"
echo "Директория:     $USER_DIR"
echo "  ├── $USERNAME.key"
echo "  ├── $USERNAME.crt"
echo "  └── $USERNAME.kubeconfig"
if [[ "$RENEW" == true && -d "$ARCHIVE_DIR" ]]; then
    echo "Архив:          $ARCHIVE_DIR"
fi
echo ""
echo "Использование:"
echo "  kubectl --kubeconfig=$OUTPUT_FILE get pods"
echo "  export KUBECONFIG=$OUTPUT_FILE"
