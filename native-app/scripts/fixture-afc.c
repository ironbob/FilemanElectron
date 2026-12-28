// Test-only AFC ABI. No USB operations. All data belongs to the temporary
// fixture directory created by verify-devices.py, including pairing state.
#include <libimobiledevice/afc.h>
#include <libimobiledevice/lockdown.h>
#include <usbmuxd.h>
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static const char *serial = "00008110-0123456789ABCDEF";
static int client;
static void resolve(char *out, const char *suffix) {
    const char *base = getenv("FILEMAN_TEST_AFC");
    if (!base || !strstr(base, "/fileman-loopback-") || suffix[0] != '/' ||
        strstr(suffix, "/..") || snprintf(out, PATH_MAX, "%s%s", base, suffix) >= PATH_MAX) abort();
}
static void sandbox(char *out, const char *path) {
    char file[PATH_MAX];
    if (path[0] != '/' || snprintf(file, sizeof(file), "/media%s", path) >= (int)sizeof(file)) abort();
    resolve(out, file);
}
static int marked(const char *name) {
    char path[PATH_MAX];
    resolve(path, name);
    return access(path, F_OK) == 0;
}
static void mark(const char *name) {
    char path[PATH_MAX];
    resolve(path, name);
    int fd = open(path, O_CREAT | O_EXCL, 0600);
    if (fd >= 0) close(fd);
}
static void release(char **array) {
    if (!array) return;
    for (int i = 0; array[i]; i++) free(array[i]);
    free(array);
}

idevice_error_t idevice_get_device_list(char ***list, int *count) {
    *list = calloc(2, sizeof(char *));
    *count = !marked("/unplugged");
    if (*count) (*list)[0] = strdup(serial);
    return 0;
}
idevice_error_t idevice_device_list_free(char **list) { release(list); return 0; }
idevice_error_t idevice_new(idevice_t *device, const char *id) {
    if (strcmp(id, serial) || marked("/unplugged")) return IDEVICE_E_NO_DEVICE;
    *device = (idevice_t)&client;
    return 0;
}
idevice_error_t idevice_free(idevice_t d) { return 0; }
int usbmuxd_read_pair_record(const char *id, char **record, uint32_t *size) {
    if (strcmp(id, serial) || !marked("/trusted")) return -1;
    *record = strdup("ok"); *size = 2;
    return 0;
}
lockdownd_error_t lockdownd_client_new(idevice_t d, lockdownd_client_t *c, const char *label) {
    *c = (lockdownd_client_t)&client;
    return 0;
}
lockdownd_error_t lockdownd_client_new_with_handshake(idevice_t d, lockdownd_client_t *c, const char *label) {
    if (!marked("/trusted") || marked("/revoked")) return LOCKDOWN_E_INVALID_HOST_ID;
    return lockdownd_client_new(d, c, label);
}
lockdownd_error_t lockdownd_client_free(lockdownd_client_t c) { return 0; }
lockdownd_error_t lockdownd_pair(lockdownd_client_t c, lockdownd_pair_record_t record) {
    if (marked("/denied")) return LOCKDOWN_E_USER_DENIED_PAIRING;
    if (!marked("/prompt")) {
        mark("/prompt");
        return LOCKDOWN_E_PAIRING_DIALOG_RESPONSE_PENDING;
    }
    char path[PATH_MAX];
    resolve(path, "/revoked");
    unlink(path);
    mark("/trusted");
    return 0;
}
afc_error_t afc_client_start_service(idevice_t d, afc_client_t *c, const char *label) {
    if (!marked("/trusted") || marked("/revoked")) return AFC_E_PERM_DENIED;
    *c = (afc_client_t)&client;
    return 0;
}
afc_error_t afc_client_free(afc_client_t c) { return 0; }
afc_error_t afc_dictionary_free(char **list) { release(list); return 0; }
afc_error_t afc_read_directory(afc_client_t c, const char *path, char ***out) {
    char file[PATH_MAX]; sandbox(file, path);
    DIR *dir = opendir(file);
    if (!dir) return AFC_E_OBJECT_NOT_FOUND;
    *out = calloc(2048, sizeof(char *));
    struct dirent *entry;
    int n = 0;
    while ((entry = readdir(dir)) && n < 2047) (*out)[n++] = strdup(entry->d_name);
    closedir(dir);
    return 0;
}
afc_error_t afc_get_file_info(afc_client_t c, const char *path, char ***out) {
    char file[PATH_MAX]; sandbox(file, path);
    struct stat st;
    if (lstat(file, &st)) return AFC_E_OBJECT_NOT_FOUND;
    char **v = calloc(7, sizeof(char *));
    v[0] = strdup("st_ifmt");
    v[1] = strdup(S_ISDIR(st.st_mode) ? "S_IFDIR" : S_ISLNK(st.st_mode) ? "S_IFLNK" : "S_IFREG");
    v[2] = strdup("st_size");
    asprintf(&v[3], "%lld", (long long)st.st_size);
    v[4] = strdup("st_mtime");
    asprintf(&v[5], "%lld", (long long)st.st_mtime * 1000000000LL);
    *out = v;
    return 0;
}
afc_error_t afc_make_directory(afc_client_t c, const char *path) {
    char file[PATH_MAX]; sandbox(file, path);
    if (strstr(path, "denied")) return AFC_E_PERM_DENIED;
    return mkdir(file, 0700) ? AFC_E_IO_ERROR : 0;
}
afc_error_t afc_rename_path(afc_client_t c, const char *src, const char *dst) {
    char a[PATH_MAX], b[PATH_MAX]; sandbox(a, src); sandbox(b, dst);
    return renamex_np(a, b, RENAME_EXCL) ? AFC_E_IO_ERROR : 0;
}
afc_error_t afc_remove_path(afc_client_t c, const char *path) {
    char file[PATH_MAX]; sandbox(file, path);
    return remove(file) ? AFC_E_IO_ERROR : 0;
}
afc_error_t afc_file_open(afc_client_t c, const char *path, afc_file_mode_t mode, uint64_t *handle) {
    char file[PATH_MAX]; sandbox(file, path);
    int fd = open(file, O_NOFOLLOW | (mode == AFC_FOPEN_RDONLY ? O_RDONLY : O_WRONLY | O_CREAT | O_EXCL), 0600);
    if (fd < 0) return AFC_E_IO_ERROR;
    *handle = (uint64_t)fd;
    return 0;
}
afc_error_t afc_file_close(afc_client_t c, uint64_t handle) {
    return close((int)handle) ? AFC_E_IO_ERROR : 0;
}
afc_error_t afc_file_read(afc_client_t c, uint64_t handle, char *data, uint32_t len, uint32_t *got) {
    if (marked("/unplug-on-read")) {
        mark("/unplugged");
        return AFC_E_MUX_ERROR;
    }
    ssize_t n = read((int)handle, data, len > 16384 ? 16384 : len);
    if (n < 0) return AFC_E_IO_ERROR;
    *got = (uint32_t)n;
    return n == 0 ? AFC_E_END_OF_DATA : 0;
}
afc_error_t afc_file_write(afc_client_t c, uint64_t handle, const char *data, uint32_t len, uint32_t *sent) {
    if (len > 65536) return AFC_E_TOO_MUCH_DATA;
    if (marked("/slow")) { mark("/writing"); usleep(30000); }
    if (marked("/full")) return AFC_E_NO_SPACE_LEFT;
    ssize_t n = write((int)handle, data, len > 12017 ? 12017 : len);
    if (n < 0) return AFC_E_IO_ERROR;
    *sent = (uint32_t)n;
    return 0;
}
