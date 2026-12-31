/* Gem build configuration for iOS (stands in for autoconf's config.h) */
#pragma once
#define HAVE_LIBFTGL 1
#define HAVE_FTFONT_H 1      /* FTFont.h here is the CoreText implementation */
#define HAVE_PTHREAD 1
#define HAVE_S_STUFF_H 1
#define HAVE_M_IMP_H 1
#define HAVE_UNISTD_H 1
#define HAVE_DLFCN_H 1
#define SIZEOF_VOID_P 8
#define SIZEOF_UNSIGNED_INT 4
#include <sys/select.h>      /* videoBase.cpp relies on another header pulling this in */
