#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <unistd.h>
#include <sys/stat.h>
#include "httpd.h"
#include "tweaks.h"
#include "dump.h"
#include "usb.h"
#include "log.h"
#include "ops.h"

#define PID_FILE         "/tmp/tweaksd.pid"
#define PERSIST_DIR      "/data_persist/tweaks"
#define PERSIST_BIN      PERSIST_DIR "/installer/tweaksd"
#define PERSIST_AUTOSTART PERSIST_DIR "/autostart.sh"
#ifndef VERSION
#define VERSION     "2.0.0"
#endif

static tweak_list_t current_list;

static void refresh_tweak_list(void) {
    memset(&current_list, 0, sizeof(current_list));
    tweaks_scan_installed(&current_list);

    tweak_list_t *avail = malloc(sizeof(tweak_list_t));
    if (avail) {
        memset(avail, 0, sizeof(*avail));
        tweaks_scan_available(avail);
        tweaks_merge_lists(&current_list, avail);
        free(avail);
    }

    char usb_dir[MAX_PATH];
    if (usb_find_tweaks_dir(usb_dir, sizeof(usb_dir)) == 0) {
        tweak_list_t *usb_list = malloc(sizeof(tweak_list_t));
        if (usb_list) {
            memset(usb_list, 0, sizeof(*usb_list));
            tweaks_scan_usb(usb_list, usb_dir);
            tweaks_merge_lists(&current_list, usb_list);
            free(usb_list);
        }
    }
}

/* ─── Firewall ─── */

static void open_firewall_port(int port) {
    char cmd[192];
    snprintf(cmd, sizeof(cmd),
        "iptables -C INPUT -i wlan0 -p tcp --dport %d -j ACCEPT 2>/dev/null || "
        "iptables -I INPUT -i wlan0 -p tcp --dport %d -j ACCEPT 2>/dev/null",
        port, port);
    system(cmd);
}

/* ─── Status API ─── */

static void handle_ssh_check(http_request_t *req) {
    int port22_listening = 0;
    struct stat st;
    if (stat("/var/run/sshd_tweaks.pid", &st) == 0) {
        char pidbuf[16] = "";
        FILE *f = fopen("/var/run/sshd_tweaks.pid", "r");
        if (f) { fgets(pidbuf, sizeof(pidbuf), f); fclose(f); }
        int pid = atoi(pidbuf);
        if (pid > 0 && kill(pid, 0) == 0)
            port22_listening = 1;
    }

    int port36000_listening = 0;
    if (stat("/var/run/sshd.pid", &st) == 0)
        port36000_listening = 1;

    char json[256];
    snprintf(json, sizeof(json),
        "{\"port_22\":%s,\"port_36000\":%s}",
        port22_listening ? "true" : "false",
        port36000_listening ? "true" : "false");
    http_respond_json(req, 200, json);
}

static void handle_wifi_status(http_request_t *req) {
    int wifi_up = 0;
    struct stat st;
    if (stat("/sys/class/net/wlan0", &st) == 0)
        wifi_up = 1;

    char json[256];
    snprintf(json, sizeof(json),
        "{\"wifi_ap\":%s,\"ip\":\"192.168.53.1\"}",
        wifi_up ? "true" : "false");
    http_respond_json(req, 200, json);
}

static void handle_firewall_open(http_request_t *req) {
    const char *port_str = req->path + strlen("/api/firewall/open/");
    int port = atoi(port_str);
    if (port < 1 || port > 65535) {
        http_respond_error(req, 400, "invalid port");
        return;
    }
    open_firewall_port(port);
    tweaksd_log("FIREWALL", "-", "opened port");
    char json[128];
    snprintf(json, sizeof(json), "{\"ok\":true,\"port\":%d}", port);
    http_respond_json(req, 200, json);
}

/* ─── Async operation status ─── */

static void handle_op_status(http_request_t *req) {
    char json[4096];
    ops_get_status(json, sizeof(json));
    http_respond_json(req, 200, json);
}

static void child_close_fds(http_request_t *req) {
    close(httpd_server_fd());
    close(req->client_fd);
}

/* ─── Tweak management API ─── */

static void handle_list(http_request_t *req) {
    refresh_tweak_list();
    char *json = malloc(16384);
    if (!json) { http_respond_error(req, 500, "out of memory"); return; }
    tweaks_list_to_json(&current_list, json, 16384);
    http_respond_json(req, 200, json);
    free(json);
}

static void handle_setup(http_request_t *req) {
    const char *id = req->path + strlen("/api/tweaks/setup/");
    if (!id[0]) {
        http_respond_error(req, 400, "missing tweak id");
        return;
    }
    refresh_tweak_list();
    char result[4096];
    tweaks_setup(id, &current_list, result, sizeof(result));
    int ok = strstr(result, "\"ok\":true") != NULL;
    tweaksd_log("SETUP", id, ok ? "OK" : "FAIL");
    http_respond_json(req, ok ? 200 : 500, result);
}

static void handle_install(http_request_t *req) {
    if (ops_is_busy()) {
        http_respond_json(req, 409,
            "{\"ok\":false,\"error\":\"another operation in progress\"}");
        return;
    }
    if (!dump_exists()) {
        http_respond_json(req, 403,
            "{\"ok\":false,\"error\":\"system dump required before installing tweaks\"}");
        return;
    }

    const char *id = req->path + strlen("/api/tweaks/install/");
    if (!id[0]) {
        http_respond_error(req, 400, "missing tweak id");
        return;
    }

    refresh_tweak_list();

    char depcheck[2048];
    if (tweaks_check_depends(id, &current_list, depcheck, sizeof(depcheck))) {
        http_respond_json(req, 409, depcheck);
        return;
    }

    char conflicts[2048];
    tweaks_check_conflicts(id, &current_list, conflicts, sizeof(conflicts));
    if (strstr(conflicts, "\"type\"")) {
        char resp[4096];
        snprintf(resp, sizeof(resp),
                 "{\"ok\":false,\"error\":\"conflicts detected\",\"details\":%s}",
                 conflicts);
        http_respond_json(req, 409, resp);
        return;
    }

    pid_t pid = fork();
    if (pid < 0) {
        http_respond_json(req, 500, "{\"ok\":false,\"error\":\"fork failed\"}");
        return;
    }
    if (pid == 0) {
        child_close_fds(req);
        char result[4096];
        tweaks_install(id, &current_list, result, sizeof(result));
        int ok = strstr(result, "\"ok\":true") != NULL;
        tweaksd_log("INSTALL", id, ok ? "OK" : "FAIL");
        ops_child_done(result);
    }
    ops_set_running("install", id, pid);
    http_respond_json(req, 202,
        "{\"status\":\"running\",\"op\":\"install\"}");
}

static void handle_uninstall(http_request_t *req) {
    if (ops_is_busy()) {
        http_respond_json(req, 409,
            "{\"ok\":false,\"error\":\"another operation in progress\"}");
        return;
    }
    const char *id = req->path + strlen("/api/tweaks/uninstall/");
    if (!id[0]) {
        http_respond_error(req, 400, "missing tweak id");
        return;
    }

    refresh_tweak_list();

    char rdeps[2048];
    if (tweaks_check_rdeps(id, &current_list, rdeps, sizeof(rdeps))) {
        http_respond_json(req, 409, rdeps);
        return;
    }

    pid_t pid = fork();
    if (pid < 0) {
        http_respond_json(req, 500, "{\"ok\":false,\"error\":\"fork failed\"}");
        return;
    }
    if (pid == 0) {
        child_close_fds(req);
        char result[4096];
        tweaks_uninstall(id, result, sizeof(result));
        int ok = strstr(result, "\"ok\":true") != NULL;
        tweaksd_log("UNINSTALL", id, ok ? "OK" : "FAIL");
        ops_child_done(result);
    }
    ops_set_running("uninstall", id, pid);
    http_respond_json(req, 202,
        "{\"status\":\"running\",\"op\":\"uninstall\"}");
}

static void handle_update(http_request_t *req) {
    if (ops_is_busy()) {
        http_respond_json(req, 409,
            "{\"ok\":false,\"error\":\"another operation in progress\"}");
        return;
    }
    if (!dump_exists()) {
        http_respond_json(req, 403,
            "{\"ok\":false,\"error\":\"system dump required\"}");
        return;
    }
    const char *id = req->path + strlen("/api/tweaks/update/");
    if (!id[0]) {
        http_respond_error(req, 400, "missing tweak id");
        return;
    }
    refresh_tweak_list();

    char depcheck[2048];
    if (tweaks_check_depends(id, &current_list, depcheck, sizeof(depcheck))) {
        http_respond_json(req, 409, depcheck);
        return;
    }

    char conflicts[2048];
    tweaks_check_conflicts(id, &current_list, conflicts, sizeof(conflicts));
    if (strstr(conflicts, "\"type\"")) {
        char resp[4096];
        snprintf(resp, sizeof(resp),
                 "{\"ok\":false,\"error\":\"conflicts detected\",\"details\":%s}",
                 conflicts);
        http_respond_json(req, 409, resp);
        return;
    }

    pid_t pid = fork();
    if (pid < 0) {
        http_respond_json(req, 500, "{\"ok\":false,\"error\":\"fork failed\"}");
        return;
    }
    if (pid == 0) {
        child_close_fds(req);
        char result[4096];
        tweaks_update(id, &current_list, result, sizeof(result));
        int ok = strstr(result, "\"ok\":true") != NULL;
        tweaksd_log("UPDATE", id, ok ? "OK" : "FAIL");
        ops_child_done(result);
    }
    ops_set_running("update", id, pid);
    http_respond_json(req, 202,
        "{\"status\":\"running\",\"op\":\"update\"}");
}

static void handle_status(http_request_t *req) {
    const char *id = req->path + strlen("/api/tweaks/status/");
    if (!id[0]) {
        http_respond_error(req, 400, "missing tweak id");
        return;
    }
    char result[2048];
    tweaks_check_status(id, result, sizeof(result));
    http_respond_json(req, 200, result);
}

static void handle_conflicts(http_request_t *req) {
    const char *id = req->path + strlen("/api/tweaks/conflicts/");
    if (!id[0]) {
        http_respond_error(req, 400, "missing tweak id");
        return;
    }
    refresh_tweak_list();
    char result[4096];
    tweaks_check_conflicts(id, &current_list, result, sizeof(result));
    http_respond_json(req, 200, result);
}

static void handle_dump_status(http_request_t *req) {
    char result[512];
    dump_get_status(result, sizeof(result));
    http_respond_json(req, 200, result);
}

static void handle_dump_create(http_request_t *req) {
    if (ops_is_busy()) {
        http_respond_json(req, 409,
            "{\"ok\":false,\"error\":\"another operation in progress\"}");
        return;
    }
    char usb_dir[MAX_PATH];
    if (usb_ensure_dump_dir(usb_dir, sizeof(usb_dir)) != 0) {
        http_respond_json(req, 503,
            "{\"ok\":false,\"error\":\"no USB drive found\"}");
        return;
    }

    pid_t pid = fork();
    if (pid < 0) {
        http_respond_json(req, 500, "{\"ok\":false,\"error\":\"fork failed\"}");
        return;
    }
    if (pid == 0) {
        child_close_fds(req);
        int ok = (dump_create(usb_dir) == 0);
        tweaksd_log("DUMP", NULL, ok ? "created" : "FAIL");
        ops_child_done(ok ? "{\"ok\":true}" : "{\"ok\":false,\"error\":\"dump creation failed\"}");
    }
    ops_set_running("dump_create", NULL, pid);
    http_respond_json(req, 202,
        "{\"status\":\"running\",\"op\":\"dump_create\"}");
}

static void handle_usb_scan(http_request_t *req) {
    usb_mounts_t mounts;
    usb_scan_mounts(&mounts);

    char usb_dir[MAX_PATH];
    int has_tweaks = (usb_find_tweaks_dir(usb_dir, sizeof(usb_dir)) == 0);

    tweak_list_t *usb_list = malloc(sizeof(tweak_list_t));
    if (!usb_list) { http_respond_error(req, 500, "out of memory"); return; }
    memset(usb_list, 0, sizeof(*usb_list));
    if (has_tweaks) tweaks_scan_usb(usb_list, usb_dir);

    int json_cap = 16384;
    char *json = malloc(json_cap);
    if (!json) { free(usb_list); http_respond_error(req, 500, "out of memory"); return; }
    int pos = snprintf(json, json_cap,
        "{\"usb_mounted\":%s,\"mount_count\":%d,\"tweaks_dir\":%s,\"tweaks\":[",
        mounts.count > 0 ? "true" : "false",
        mounts.count,
        has_tweaks ? "true" : "false");

    int first = 1;
    refresh_tweak_list();
    for (int u = 0; u < usb_list->count; u++) {
        int installed = 0;
        int update = 0;
        for (int i = 0; i < current_list.count; i++) {
            if (strcmp(current_list.tweaks[i].id, usb_list->tweaks[u].id) == 0) {
                installed = current_list.tweaks[i].installed;
                if (installed && version_compare(usb_list->tweaks[u].version,
                                    current_list.tweaks[i].installed_version) > 0)
                    update = 1;
                break;
            }
        }
        if (pos >= json_cap - 512) break;
        if (!first) json[pos++] = ',';
        first = 0;
        char esc_id[128], esc_name[256], esc_ver[64];
        json_escape(usb_list->tweaks[u].id, esc_id, sizeof(esc_id));
        json_escape(usb_list->tweaks[u].name, esc_name, sizeof(esc_name));
        json_escape(usb_list->tweaks[u].version, esc_ver, sizeof(esc_ver));
        pos += snprintf(json + pos, json_cap - pos,
            "{\"id\":\"%s\",\"name\":\"%s\",\"version\":\"%s\","
            "\"installed\":%s,\"update\":%s}",
            esc_id, esc_name, esc_ver,
            installed ? "true" : "false",
            update ? "true" : "false");
    }

    snprintf(json + pos, json_cap - pos, "]}");
    http_respond_json(req, 200, json);
    free(json);
    free(usb_list);
}

static void handle_version(http_request_t *req) {
    char json[256];
    snprintf(json, sizeof(json),
        "{\"version\":\"%s\",\"dump_exists\":%s}",
        VERSION, dump_exists() ? "true" : "false");
    http_respond_json(req, 200, json);
}

static void handle_backups_export(http_request_t *req) {
    usb_mounts_t mounts;
    usb_scan_mounts(&mounts);
    if (mounts.count == 0) {
        http_respond_json(req, 503,
            "{\"ok\":false,\"error\":\"no USB drive found\"}");
        return;
    }
    if (tweaks_export_backups(mounts.mount_points[0]) == 0) {
        tweaksd_log("EXPORT", NULL, "backups to USB");
        http_respond_json(req, 200, "{\"ok\":true}");
    } else {
        http_respond_json(req, 500,
            "{\"ok\":false,\"error\":\"backup export failed\"}");
    }
}

static void handle_log(http_request_t *req) {
    char *json = malloc(LOG_MAX_READ);
    if (!json) { http_respond_error(req, 500, "out of memory"); return; }
    tweaksd_log_read(json, LOG_MAX_READ, 100);
    http_respond_json(req, 200, json);
    free(json);
}

static void handle_reboot(http_request_t *req) {
    tweaksd_log("REBOOT", "-", "user requested reboot");
    http_respond_json(req, 200, "{\"ok\":true}");
    if (fork() == 0) {
        sync();
        sleep(2);
        system("reboot");
        _exit(0);
    }
}

static void handle_log_export(http_request_t *req) {
    usb_mounts_t mounts;
    usb_scan_mounts(&mounts);
    if (mounts.count == 0) {
        http_respond_json(req, 503,
            "{\"ok\":false,\"error\":\"no USB drive found\"}");
        return;
    }
    if (tweaksd_log_export(mounts.mount_points[0]) == 0) {
        http_respond_json(req, 200, "{\"ok\":true}");
    } else {
        http_respond_json(req, 500,
            "{\"ok\":false,\"error\":\"log export failed\"}");
    }
}

/* ─── Wizard / Manager API ─── */

static void handle_wizard_state(http_request_t *req) {
    struct stat st;
    int installed = (stat(PERSIST_BIN, &st) == 0 && (st.st_mode & S_IXUSR));
    char json[256];
    snprintf(json, sizeof(json),
        "{\"version\":\"%s\",\"manager_installed\":%s}",
        VERSION, installed ? "true" : "false");
    http_respond_json(req, 200, json);
}

static void handle_manager_status(http_request_t *req) {
    struct stat st;
    int installed = (stat(PERSIST_BIN, &st) == 0 && (st.st_mode & S_IXUSR));
    int daemon_on_boot = (stat(PERSIST_AUTOSTART, &st) == 0);
    char json[256];
    snprintf(json, sizeof(json),
        "{\"installed\":%s,\"running\":true,\"version\":\"%s\",\"daemon_on_boot\":%s}",
        installed ? "true" : "false",
        VERSION,
        daemon_on_boot ? "true" : "false");
    http_respond_json(req, 200, json);
}

static void handle_manager_setup(http_request_t *req) {
    system("mkdir -p " PERSIST_DIR "/installer " PERSIST_DIR "/tweaks " PERSIST_DIR "/backups");

    char self_path[256];
    ssize_t len = readlink("/proc/self/exe", self_path, sizeof(self_path) - 1);
    if (len <= 0) {
        http_respond_json(req, 500, "{\"ok\":false,\"error\":\"cannot find binary\"}");
        return;
    }
    self_path[len] = '\0';

    char cmd[512];
    snprintf(cmd, sizeof(cmd), "cp '%s' '%s' && chmod 755 '%s'",
             self_path, PERSIST_BIN, PERSIST_BIN);
    if (system(cmd) != 0) {
        http_respond_json(req, 500, "{\"ok\":false,\"error\":\"copy failed\"}");
        return;
    }

    FILE *f = fopen(PERSIST_AUTOSTART, "w");
    if (f) {
        fprintf(f, "#!/bin/sh\n" PERSIST_BIN " &\n");
        fclose(f);
        system("chmod 755 " PERSIST_AUTOSTART);
    }

    struct stat st;
    if (stat(PERSIST_BIN, &st) == 0) {
        tweaksd_log("MANAGER", "setup", "installed to " PERSIST_DIR);
        http_respond_json(req, 200, "{\"ok\":true}");
    } else {
        http_respond_json(req, 500, "{\"ok\":false,\"error\":\"verification failed\"}");
    }
}

static void handle_manager_uninstall(http_request_t *req) {
    system("rm -f " PERSIST_AUTOSTART);
    system("rm -f " PERSIST_BIN);

    struct stat st;
    if (stat(PERSIST_BIN, &st) != 0) {
        tweaksd_log("MANAGER", "uninstall", "removed from " PERSIST_DIR);
        http_respond_json(req, 200, "{\"ok\":true}");
    } else {
        http_respond_json(req, 500, "{\"ok\":false,\"error\":\"removal failed\"}");
    }
}

/* ─── Lifecycle ─── */

static void write_pidfile(void) {
    FILE *f = fopen(PID_FILE, "w");
    if (f) { fprintf(f, "%d\n", getpid()); fclose(f); }
}

static void cleanup(int sig) {
    (void)sig;
    unlink(PID_FILE);
    httpd_stop();
    _exit(0);
}

static void daemonize(void) {
    pid_t pid = fork();
    if (pid < 0) exit(1);
    if (pid > 0) exit(0);
    setsid();
    pid = fork();
    if (pid < 0) exit(1);
    if (pid > 0) exit(0);
    close(STDIN_FILENO);
    close(STDOUT_FILENO);
    close(STDERR_FILENO);
}

int main(int argc, char **argv) {
    int foreground = 0;
    const char *wizard_dir = NULL;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-f") == 0) foreground = 1;
        else if (strcmp(argv[i], "-w") == 0 && i + 1 < argc) wizard_dir = argv[++i];
    }

    /* Check if another instance is already running */
    {
        FILE *pf = fopen(PID_FILE, "r");
        if (pf) {
            char pidbuf[16] = "";
            fgets(pidbuf, sizeof(pidbuf), pf);
            fclose(pf);
            int old_pid = atoi(pidbuf);
            if (old_pid > 0 && kill(old_pid, 0) == 0) {
                fprintf(stderr, "tweaksd: already running (pid %d)\n", old_pid);
                return 1;
            }
        }
    }

    if (!foreground) daemonize();

    signal(SIGTERM, cleanup);
    signal(SIGINT, cleanup);
    signal(SIGPIPE, SIG_IGN);

    write_pidfile();
    tweaks_init();
    ops_init();
    tweaksd_log("START", "-", "tweaksd v" VERSION " started");

    if (httpd_init() != 0) {
        fprintf(stderr, "tweaksd: cannot bind to port %d\n", HTTP_PORT);
        return 1;
    }

    if (wizard_dir)
        httpd_set_static_dir(wizard_dir);

    /* Wizard / Manager API */
    httpd_add_route("/api/wizard/state",       HTTP_GET,  handle_wizard_state);
    httpd_add_route("/api/manager/status",     HTTP_GET,  handle_manager_status);
    httpd_add_route("/api/manager/setup",      HTTP_POST, handle_manager_setup);
    httpd_add_route("/api/manager/uninstall",  HTTP_POST, handle_manager_uninstall);

    /* Operation status (async polling) */
    httpd_add_route("/api/op/status",          HTTP_GET,  handle_op_status);

    /* Status API */
    httpd_add_route("/api/ssh/check",          HTTP_GET,  handle_ssh_check);
    httpd_add_route("/api/wifi/status",        HTTP_GET,  handle_wifi_status);
    httpd_add_route("/api/firewall/open/",     HTTP_POST, handle_firewall_open);

    /* Tweak management API */
    httpd_add_route("/api/tweaks/setup/",      HTTP_POST, handle_setup);
    httpd_add_route("/api/tweaks/install/",    HTTP_POST, handle_install);
    httpd_add_route("/api/tweaks/uninstall/",  HTTP_POST, handle_uninstall);
    httpd_add_route("/api/tweaks/update/",     HTTP_POST, handle_update);
    httpd_add_route("/api/tweaks/status/",     HTTP_GET,  handle_status);
    httpd_add_route("/api/tweaks/conflicts/",  HTTP_GET,  handle_conflicts);
    httpd_add_route("/api/tweaks/list",        HTTP_GET,  handle_list);
    httpd_add_route("/api/dump/status",        HTTP_GET,  handle_dump_status);
    httpd_add_route("/api/dump/create",        HTTP_POST, handle_dump_create);
    httpd_add_route("/api/usb/scan",           HTTP_GET,  handle_usb_scan);
    httpd_add_route("/api/backups/export",     HTTP_POST, handle_backups_export);
    httpd_add_route("/api/log",                HTTP_GET,  handle_log);
    httpd_add_route("/api/log/export",         HTTP_POST, handle_log_export);
    httpd_add_route("/api/version",            HTTP_GET,  handle_version);
    httpd_add_route("/api/system/reboot",      HTTP_POST, handle_reboot);

    httpd_run();
    return 0;
}
