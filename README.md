# k8s-user-gen

Bash-скрипт для генерации клиентских kubeconfig-файлов (X.509) для пользователей Kubernetes. Запускается от имени администратора кластера на master-ноде. Поддерживает создание, продление (renew) с автоматическим архивированием старых ключей и настройку RBAC.

---

## Содержание

- [Возможности](#возможности)
- [Требования](#требования)
- [Установка](#установка)
- [Конфигурация](#конфигурация)
- [Использование](#использование)
- [Примеры](#примеры)
- [Структура директорий](#структура-директорий)
- [Архивирование при renew](#архивирование-при-renew)
- [Безопасность](#безопасность)
- [Устранение неполадок](#устранение-неполадок)

---

## Возможности

- Генерация X.509 клиентских сертификатов, подписанных CA Kubernetes
- Автоматическое создание `ClusterRoleBinding` для указанной роли
- Сборка полноценного `kubeconfig` с встроенными (embed) сертификатами
- Автоопределение endpoint API-сервера из текущего админского контекста `kubectl`
- Продление сертификата (`--renew`) с архивированием предыдущей версии
- Хранение всех артефактов пользователя в изолированной директории
- Валидация входных параметров и зависимостей

---

## Требования

- **ОС:** Linux (master-нода Kubernetes)
- **Права:** root (доступ к `/etc/kubernetes/pki/ca.crt` и `ca.key`)
- **Зависимости:**
  - `kubectl` (настроенный на административный контекст)
  - `openssl`
  - `base64`

---

## Установка

```bash
# 1. Скопируйте скрипт
sudo tee /usr/local/bin/k8s-user-gen.sh &gt; /dev/null &lt;&lt;'SCRIPT'
# (вставьте сюда содержимое скрипта)
SCRIPT

sudo chmod +x /usr/local/bin/k8s-user-gen.sh

# 2. Создайте конфигурационный файл
sudo mkdir -p /etc/kubernetes /var/lib/kubernetes/user-configs

sudo tee /etc/kubernetes/k8s-user-gen.conf &gt; /dev/null &lt;&lt;'EOF'
K8S_CA_CERT="/etc/kubernetes/pki/ca.crt"
K8S_CA_KEY="/etc/kubernetes/pki/ca.key"
OUTPUT_DIR="/var/lib/kubernetes/user-configs"
DEFAULT_NAMESPACE="default"
DEFAULT_EXPIRY_DAYS=365
EOF
```

---

## Конфигурация

Файл /etc/kubernetes/k8s-user-gen.conf задаёт глобальные параметры:

| Переменная            | Описание                                       | Пример                             |
| --------------------- | ---------------------------------------------- | ---------------------------------- |
| `K8S_CA_CERT`         | Путь к публичному сертификату CA Kubernetes    | `/etc/kubernetes/pki/ca.crt`       |
| `K8S_CA_KEY`          | Путь к приватному ключу CA Kubernetes          | `/etc/kubernetes/pki/ca.key`       |
| `OUTPUT_DIR`          | Корневая директория для выдачи конфигов        | `/var/lib/kubernetes/user-configs` |
| `DEFAULT_NAMESPACE`   | Namespace по умолчанию для новых пользователей | `default`                          |
| `DEFAULT_EXPIRY_DAYS` | Срок действия сертификата в днях               | `365`                              |

Все параметры (кроме путей к CA) можно переопределить через аргументы командной строки.

---

## Использование

```bash
k8s-user-gen.sh -u <username> -r <clusterrole> [опции]
```

## Аргументы

| Аргумент          | Описание                               | Обязательный |
| ----------------- | -------------------------------------- | ------------ |
| `-u, --user`      | Имя пользователя                       | Да           |
| `-r, --role`      | Имя существующего `ClusterRole`        | Да           |
| `-n, --namespace` | Namespace по умолчанию в context       | Нет          |
| `-e, --expiry`    | Срок действия сертификата (дни)        | Нет          |
| `-c, --config`    | Путь к конфигурационному файлу скрипта | Нет          |
| `--renew`         | Пересоздать сертификат и kubeconfig    | Нет          |
| `-h, --help`      | Справка                                | Нет          |

---

## Примеры

Создание нового пользователя

```bash
sudo k8s-user-gen.sh -u developer -r edit -n dev
```

Результат:
- Создаётся директория /var/lib/kubernetes/user-configs/developer/
- Генерируются developer.key, developer.crt, developer.kubeconfig
- Создаётся ClusterRoleBinding developer-binding

Создание с ограниченным сроком действия

```bash
sudo k8s-user-gen.sh -u contractor -r view -e 30
```

Продление (renew) сертификата

```bash
sudo k8s-user-gen.sh -u developer -r edit --renew
```

При --renew:
- Старые .kubeconfig, .key, .crt копируются в archive/ с таймстампом
- Старый ClusterRoleBinding удаляется
- Генерируется новый комплект ключей и конфиг

---

## Использование выданного конфига

```bash
# Прямое указание
kubectl --kubeconfig=/var/lib/kubernetes/user-configs/developer/developer.kubeconfig get pods

# Через переменную окружения
export KUBECONFIG=/var/lib/kubernetes/user-configs/developer/developer.kubeconfig
kubectl get pods
```

---

## Структура директорий

```plain
/var/lib/kubernetes/user-configs/
└── <username>/
    ├── <username>.key          # Приватный ключ пользователя
    ├── <username>.crt          # Клиентский сертификат (X.509)
    ├── <username>.kubeconfig   # Готовый конфиг для kubectl
    └── archive/
        ├── <username>_20260730_184712.kubeconfig
        ├── <username>_20260730_184712.key
        └── <username>_20260730_184712.crt
```

---

## Архивирование при renew

При каждом вызове с флагом --renew предыдущая версия комплекта сохраняется в поддиректорию archive/ с именем, содержащим дату и время:

```plain
archive/developer_20260730_184712.kubeconfig
```

Это позволяет:
- Восстановить доступ в случае проблем с новым ключом
- Вести аудит истории выдачи сертификатов
- Отслеживать сроки жизни предыдущих ключей

---

## Безопасность

- Права на файлы: kubeconfig и .key создаются с правами 600 (только владелец)
- Хранение CA-ключа: скрипт требует доступа к ca.key — запускайте только на защищённой master-ноде
- Нет временных файлов: все промежуточные артефакты создаются в директории пользователя, CSR удаляется после подписания
- Embed-сертификаты: в kubeconfig сертификаты встраиваются в base64, файл является self-contained

---

## Устранение неполадок

| Ошибка                               | Причина                                      | Решение                                                                       |
| ------------------------------------ | -------------------------------------------- | ----------------------------------------------------------------------------- |
| `Нет доступа к CA cert/key`          | Скрипт запущен без root                      | Используйте `sudo`                                                            |
| `ClusterRole 'X' не существует`      | Указана несуществующая роль                  | Проверьте `kubectl get clusterrole`                                           |
| `Не удалось определить API endpoint` | Текущий kubectl контекст не настроен         | Убедитесь, что `kubectl config current-context` возвращает корректный кластер |
| `Тестовое подключение не удалось`    | API-сервер недоступен или RBAC не применился | Проверьте `kubectl get clusterrolebinding <user>-binding`                     |
