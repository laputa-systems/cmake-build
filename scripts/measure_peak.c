#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/ptrace.h>
#include <sys/resource.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static const char *const PEAK_UNAVAILABLE = "process image peak RSS was unavailable at exit";

static int parse_vmhwm(FILE *status, long long *peak) {
  char *line = NULL;
  size_t capacity = 0;
  int found = 0;
  while (getline(&line, &capacity, status) != -1) {
    if (strncmp(line, "VmHWM:", 6) != 0) {
      continue;
    }
    const char *cursor = line + 6;
    while (*cursor == ' ' || *cursor == '\t') {
      cursor++;
    }
    if (*cursor < '0' || *cursor > '9') {
      continue;
    }
    const char *digits = cursor;
    unsigned long long value = 0;
    int overflow = 0;
    while (*cursor >= '0' && *cursor <= '9') {
      unsigned digit = (unsigned)(*cursor - '0');
      if (value > ((unsigned long long)LLONG_MAX - digit) / 10) {
        overflow = 1;
      } else {
        value = value * 10 + digit;
      }
      cursor++;
    }
    if (cursor == digits || overflow) {
      continue;
    }
    while (*cursor == ' ' || *cursor == '\t') {
      cursor++;
    }
    if (strncmp(cursor, "kB", 2) != 0) {
      continue;
    }
    cursor += 2;
    while (*cursor == ' ' || *cursor == '\t' || *cursor == '\r') {
      cursor++;
    }
    if (*cursor != '\n' && *cursor != '\0') {
      continue;
    }
    if (value == 0) {
      continue;
    }
    *peak = (long long)value;
    found = 1;
    break;
  }
  free(line);
  return found ? 0 : -1;
}

static int read_peak(pid_t pid, long long *peak) {
  char path[64];
  if (snprintf(path, sizeof(path), "/proc/%ld/status", (long)pid) >= (int)sizeof(path)) {
    return -1;
  }
  FILE *status = fopen(path, "r");
  if (status == NULL) {
    return -1;
  }
  int result = parse_vmhwm(status, peak);
  fclose(status);
  return result;
}

static void reap_after_failure(pid_t pid) {
  if (kill(pid, SIGKILL) == -1 && errno != ESRCH) {
    errno = 0;
  }
  for (;;) {
    int status = 0;
    pid_t waited = waitpid(pid, &status, 0);
    if (waited == -1) {
      if (errno == EINTR) {
        continue;
      }
      return;
    }
    if (WIFEXITED(status) || WIFSIGNALED(status)) {
      return;
    }
    if (WIFSTOPPED(status)) {
      if (ptrace(PTRACE_CONT, pid, NULL, (void *)(long)SIGKILL) == -1 && errno != ESRCH) {
        return;
      }
    }
  }
}

static int fail(int tracee, int reaped, const char *message) {
  if (!reaped) {
    reap_after_failure((pid_t)tracee);
  }
  fprintf(stderr, "%s\n", message);
  return 1;
}

static int write_result(const char *path, int returncode, double cpu_seconds, long long max_rss_kib) {
  FILE *stream = fopen(path, "w");
  if (stream == NULL) {
    fprintf(stderr, "cannot write measurement result %s: %s\n", path, strerror(errno));
    return 1;
  }
  if (fprintf(stream, "{\"returncode\":%d,\"cpu_seconds\":%.17g,\"max_rss_kib\":%lld}\n",
              returncode, cpu_seconds, max_rss_kib) < 0 ||
      fclose(stream) != 0) {
    fprintf(stderr, "cannot write measurement result %s: %s\n", path, strerror(errno));
    return 1;
  }
  return 0;
}

int main(int argc, char **argv) {
  if (argc < 4) {
    fprintf(stderr, "cannot measure an empty command\n");
    return 1;
  }
  const char *output_path = argv[1];
  const char *result_path = argv[2];
  char **command = &argv[3];

  int output = open(output_path, O_WRONLY | O_CREAT | O_TRUNC, 0666);
  if (output < 0) {
    fprintf(stderr, "benchmark process setup failed: %s: %s\n", output_path, strerror(errno));
    return 1;
  }

  pid_t pid = fork();
  if (pid < 0) {
    int saved = errno;
    close(output);
    fprintf(stderr, "benchmark process setup failed: fork: %s\n", strerror(saved));
    return 1;
  }
  if (pid == 0) {
    if (prctl(PR_SET_PDEATHSIG, SIGKILL) != 0) {
      dprintf(2, "benchmark process setup failed: prctl: %s\n", strerror(errno));
      _exit(127);
    }
    if (dup2(output, STDOUT_FILENO) < 0 || dup2(output, STDERR_FILENO) < 0) {
      dprintf(2, "benchmark process setup failed: dup2: %s\n", strerror(errno));
      _exit(127);
    }
    if (output > STDERR_FILENO) {
      close(output);
    }
    if (ptrace(PTRACE_TRACEME, 0, NULL, NULL) != 0) {
      dprintf(2, "benchmark process setup failed: ptrace: %s\n", strerror(errno));
      _exit(127);
    }
    if (kill(getpid(), SIGSTOP) != 0) {
      dprintf(2, "benchmark process setup failed: SIGSTOP: %s\n", strerror(errno));
      _exit(127);
    }
    execvp(command[0], command);
    dprintf(2, "benchmark process setup failed: %s: %s\n", command[0], strerror(errno));
    _exit(127);
  }
  close(output);

  int status = 0;
  struct rusage usage;
  memset(&usage, 0, sizeof(usage));
  pid_t waited;
  do {
    waited = wait4(pid, &status, 0, &usage);
  } while (waited == -1 && errno == EINTR);
  if (waited != pid) {
    int saved = errno;
    if (waited == -1) {
      fprintf(stderr, "benchmark process could not be traced: %s\n", strerror(saved));
      return 1;
    }
    return fail(pid, 0, "benchmark process could not be traced");
  }
  int reaped = 0;
  if (!WIFSTOPPED(status) || WSTOPSIG(status) != SIGSTOP) {
    reaped = WIFEXITED(status) || WIFSIGNALED(status);
    return fail(pid, reaped, "benchmark process could not be traced");
  }
  if (ptrace(PTRACE_SETOPTIONS, pid, NULL,
             (void *)(long)(PTRACE_O_TRACEEXEC | PTRACE_O_TRACEEXIT | PTRACE_O_EXITKILL)) == -1) {
    return fail(pid, 0, "benchmark process could not be traced");
  }
  if (ptrace(PTRACE_CONT, pid, NULL, NULL) == -1) {
    return fail(pid, 0, "benchmark process could not be traced");
  }

  long long peak = -1;
  for (;;) {
    do {
      waited = wait4(pid, &status, 0, &usage);
    } while (waited == -1 && errno == EINTR);
    if (waited != pid) {
      return fail(pid, reaped, "benchmark process could not be traced");
    }
    if (WIFEXITED(status) || WIFSIGNALED(status)) {
      reaped = 1;
      if (peak < 0) {
        return fail(pid, 1, "benchmark process exited without an image RSS measurement");
      }
      int returncode = WIFEXITED(status) ? WEXITSTATUS(status) : -WTERMSIG(status);
      double cpu_seconds = (double)usage.ru_utime.tv_sec + (double)usage.ru_utime.tv_usec / 1000000.0 +
                           (double)usage.ru_stime.tv_sec + (double)usage.ru_stime.tv_usec / 1000000.0;
      return write_result(result_path, returncode, cpu_seconds, peak);
    }
    if (!WIFSTOPPED(status)) {
      return fail(pid, reaped, "unexpected benchmark process status");
    }
    unsigned int event = (unsigned int)status >> 16;
    long signal_value = 0;
    if (event == PTRACE_EVENT_EXIT) {
      if (read_peak(pid, &peak) != 0) {
        return fail(pid, 0, PEAK_UNAVAILABLE);
      }
    } else {
      signal_value = WSTOPSIG(status);
    }
    if (ptrace(PTRACE_CONT, pid, NULL, (void *)signal_value) == -1) {
      return fail(pid, 0, "benchmark process could not be traced");
    }
  }
}
