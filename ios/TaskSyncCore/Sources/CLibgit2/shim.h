#include <git2.h>

/* git_libgit2_opts takes variable arguments, which Swift cannot call. */
static inline int tasksync_set_config_search_path(int level, const char *path) {
    return git_libgit2_opts(GIT_OPT_SET_SEARCH_PATH, level, path);
}
