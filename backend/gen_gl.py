"""Derive the GL glue from Gem's own glew.h.  usage: gen_gl.py glew.h ES3/gl.h outdir
gemgl_rename.h  #define glFoo gemgl_glFoo  for every GL-1.1 function, so Gem never collides with OpenGLES
gemgl_const.h   desktop GL_* constants that the ES headers lack
gemgl_table.inc  GLEW function pointers that map straight to an ES3 entry point (ARB/EXT/... suffix dropped)
gemgl_vars.inc   the GLEW function pointer variables themselves
gemgl_stubs.c   weak "not supported on iOS" fallbacks; GemGLES.mm overrides the ones it implements"""
import os, re, sys
src, es, out = open(sys.argv[1], encoding="latin-1").read(), open(sys.argv[2]).read(), sys.argv[3]
names = sorted(set(re.findall(r"^GLAPI .*?GLAPIENTRY (gl[A-Z]\w*) *\(", src, re.M)))
consts = dict(re.findall(r"^#define (GL_[A-Z]\w*) (0x[0-9A-Fa-f]+|\d+)\s*$", src, re.M))
es_names = set(re.findall(r"\b(gl[A-Z]\w*) *\(", es))
table = [(n, re.sub(r"(ARB|EXT|APPLE|OES)$", "", n)) for n in re.findall(r"^#define (gl[A-Z]\w*) GLEW_GET_FUN", src, re.M)]
table = [(n, b) for n, b in table if b in es_names]
assert len(table) > 100 and len(names) > 300 and len(consts) > 1000, "glew.h layout changed"
os.makedirs(out, exist_ok=True)
def write(name, text):
    with open(os.path.join(out, name), "w") as f: f.write(text)
write("gemgl_rename.h", "#pragma once\n" + "".join(f"#define {n} gemgl_{n}\n" for n in names))
write("gemgl_const.h", "#pragma once\n" + "".join(f"#ifndef {k}\n#define {k} {v}\n#endif\n" for k, v in consts.items()))
write("gemgl_stubs.c", "void gemgl_unsupported(const char *name);\n" + "".join(
    f'__attribute__((weak)) long gemgl_{n}(void) {{ static int once; if (!once++) gemgl_unsupported("{n}"); return 0; }}\n' for n in names))
write("gemgl_table.inc", "".join(f'GEMGL_ENTRY(__glew{n[2:]}, "{b}")\n' for n, b in table))
write("gemgl_vars.inc", "".join(f"{t} {n};\n" for t, n in re.findall(r"^GLEW_FUN_EXPORT (\w+) (__glew\w+);", src, re.M)))
