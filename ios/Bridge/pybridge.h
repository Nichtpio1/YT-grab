#ifndef YTG_PYBRIDGE_H
#define YTG_PYBRIDGE_H

/* Tiny C bridge between Swift and the embedded Python interpreter. */

typedef void (*ytg_emit_fn)(const char *json);

/* Starts Python. home = <app>/python, paths = ':'-separated extra sys.path folders.
   Returns NULL on success, or a malloc'd error message. Call once. */
char *ytg_py_start(const char *home, const char *paths, ytg_emit_fn emitter);

/* Calls ytgrab_ios.<func>(json_arg) and returns its JSON result (malloc'd; free with ytg_free).
   Safe from any thread; blocks until the call is done. */
char *ytg_py_call(const char *func, const char *json_arg);

/* Sets the flag Python's _ytg.cancelled() reports. */
void ytg_set_cancelled(int value);

void ytg_free(char *p);

#endif
