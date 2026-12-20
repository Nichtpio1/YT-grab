#include <Python/Python.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include "pybridge.h"

static ytg_emit_fn g_emit = NULL;
static atomic_int g_cancelled = 0;
static PyObject *g_module = NULL;

/* ---- the _ytg module that Python imports ---- */

static PyObject *ytg_emit(PyObject *self, PyObject *arg) {
    const char *s = PyUnicode_AsUTF8(arg);
    if (!s) return NULL;
    if (g_emit) {
        Py_BEGIN_ALLOW_THREADS
        g_emit(s);
        Py_END_ALLOW_THREADS
    }
    Py_RETURN_NONE;
}

static PyObject *ytg_cancelled(PyObject *self, PyObject *unused) {
    return PyBool_FromLong(atomic_load(&g_cancelled));
}

static PyMethodDef ytg_methods[] = {
    {"emit", ytg_emit, METH_O, "Send a JSON event to the app."},
    {"cancelled", ytg_cancelled, METH_NOARGS, "True once the user pressed Cancel."},
    {NULL, NULL, 0, NULL}
};

static struct PyModuleDef ytg_def = {PyModuleDef_HEAD_INIT, "_ytg", NULL, -1, ytg_methods};

static PyObject *PyInit__ytg(void) { return PyModule_Create(&ytg_def); }

/* ---- helpers ---- */

static char *dup_str(const char *s) {
    size_t n = strlen(s) + 1;
    char *r = malloc(n);
    memcpy(r, s, n);
    return r;
}

/* Formats the current Python exception (with traceback) and clears it. */
static char *take_error(const char *prefix) {
    char buf[4096];
    snprintf(buf, sizeof buf, "%s", prefix);
    PyObject *exc = PyErr_GetRaisedException();
    if (exc) {
        PyObject *tb_mod = PyImport_ImportModule("traceback");
        PyObject *lines = tb_mod ? PyObject_CallMethod(tb_mod, "format_exception", "O", exc) : NULL;
        PyObject *sep = PyUnicode_FromString("");
        PyObject *text = (lines && sep) ? PyUnicode_Join(sep, lines) : PyObject_Str(exc);
        const char *t = text ? PyUnicode_AsUTF8(text) : NULL;
        if (t) {
            strncat(buf, ": ", sizeof buf - strlen(buf) - 1);
            strncat(buf, t, sizeof buf - strlen(buf) - 1);
        }
        Py_XDECREF(text); Py_XDECREF(sep); Py_XDECREF(lines); Py_XDECREF(tb_mod);
        Py_DECREF(exc);
    }
    PyErr_Clear();
    return dup_str(buf);
}

char *ytg_py_start(const char *home, const char *paths, ytg_emit_fn emitter) {
    g_emit = emitter;
    if (PyImport_AppendInittab("_ytg", PyInit__ytg) == -1)
        return dup_str("Could not register the _ytg module");

    PyStatus status;
    PyPreConfig pre;
    PyPreConfig_InitIsolatedConfig(&pre);
    pre.utf8_mode = 1;
    status = Py_PreInitialize(&pre);
    if (PyStatus_Exception(status))
        return dup_str(status.err_msg ? status.err_msg : "Python pre-init failed");

    PyConfig config;
    PyConfig_InitIsolatedConfig(&config);
    config.buffered_stdio = 0;
    config.write_bytecode = 0;
    config.install_signal_handlers = 1;
    config.site_import = 1;

    wchar_t *whome = Py_DecodeLocale(home, NULL);
    status = PyConfig_SetString(&config, &config.home, whome);
    if (PyStatus_Exception(status)) goto fail;

    /* stdlib, lib-dynload, then the app's own folders */
    config.module_search_paths_set = 1;
    char stdlib[2048], dynload[2048];
    snprintf(stdlib, sizeof stdlib, "%s/lib/python%d.%d", home, PY_MAJOR_VERSION, PY_MINOR_VERSION);
    snprintf(dynload, sizeof dynload, "%s/lib-dynload", stdlib);
    const char *fixed[] = {stdlib, dynload};
    for (int i = 0; i < 2; i++) {
        wchar_t *w = Py_DecodeLocale(fixed[i], NULL);
        status = PyWideStringList_Append(&config.module_search_paths, w);
        PyMem_RawFree(w);
        if (PyStatus_Exception(status)) goto fail;
    }
    char *copy = dup_str(paths), *save = NULL;
    for (char *p = strtok_r(copy, ":", &save); p; p = strtok_r(NULL, ":", &save)) {
        wchar_t *w = Py_DecodeLocale(p, NULL);
        status = PyWideStringList_Append(&config.module_search_paths, w);
        PyMem_RawFree(w);
        if (PyStatus_Exception(status)) { free(copy); goto fail; }
    }
    free(copy);

    status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    PyMem_RawFree(whome);
    if (PyStatus_Exception(status))
        return dup_str(status.err_msg ? status.err_msg : "Python init failed");

    g_module = PyImport_ImportModule("ytgrab_ios");
    if (!g_module) {
        char *err = take_error("Could not load the download engine");
        PyEval_SaveThread();
        return err;
    }
    PyEval_SaveThread(); /* release the GIL; calls take it with PyGILState_Ensure */
    return NULL;

fail:
    PyConfig_Clear(&config);
    PyMem_RawFree(whome);
    return dup_str(status.err_msg ? status.err_msg : "Python config failed");
}

char *ytg_py_call(const char *func, const char *json_arg) {
    if (!g_module) return dup_str("{\"ok\": false, \"error\": \"The download engine is not running\"}");
    PyGILState_STATE st = PyGILState_Ensure();
    char *result = NULL;
    PyObject *fn = PyObject_GetAttrString(g_module, func);
    PyObject *arg = fn ? PyUnicode_FromString(json_arg) : NULL;
    PyObject *res = arg ? PyObject_CallOneArg(fn, arg) : NULL;
    const char *s = res ? PyUnicode_AsUTF8(res) : NULL;
    if (s) {
        result = dup_str(s);
    } else {
        char *err = take_error(func);
        PyObject *errstr = PyUnicode_FromString(err);
        PyObject *json = PyImport_ImportModule("json");
        PyObject *dumped = (json && errstr) ? PyObject_CallMethod(json, "dumps", "O", errstr) : NULL;
        const char *d = dumped ? PyUnicode_AsUTF8(dumped) : "\"internal error\"";
        size_t n = strlen(d) + 32;
        result = malloc(n);
        snprintf(result, n, "{\"ok\": false, \"error\": %s}", d ? d : "\"internal error\"");
        PyErr_Clear();
        Py_XDECREF(dumped); Py_XDECREF(json); Py_XDECREF(errstr);
        free(err);
    }
    Py_XDECREF(res); Py_XDECREF(arg); Py_XDECREF(fn);
    PyGILState_Release(st);
    return result;
}

void ytg_set_cancelled(int value) { atomic_store(&g_cancelled, value); }

void ytg_free(char *p) { free(p); }
