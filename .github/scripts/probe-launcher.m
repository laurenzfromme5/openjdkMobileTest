#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "jni.h"

extern void loadfunctions(void);

enum { kMaxVmOptions = 12 };

static void fail(const char *why) {
    fprintf(stderr, "[probe] FEHLER: %s\n", why);
    fflush(stderr);
    exit(1);
}

// stdout in den Documents-Ordner umlenken: ueber einen von aussen geoeffneten
// PTy geht bei einem fruehen Prozesstod leicht etwas verloren, die Datei im
// Container bleibt erhalten und ist nach dem Lauf per simctl lesbar.
static NSString *gDocumentsDir = nil;

static void mirror_stdout(void) {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if ([paths count] == 0) {
        fprintf(stderr, "[probe] kein Documents-Ordner, stdout bleibt auf der Konsole\n");
        return;
    }
    gDocumentsDir = paths[0];
    NSString *logPath = [gDocumentsDir stringByAppendingPathComponent:@"probe-stdout.log"];
    if (freopen([logPath UTF8String], "w", stdout) != NULL) {
        setvbuf(stdout, NULL, _IONBF, 0);
        fprintf(stderr, "[probe] stdout -> %s\n", [logPath UTF8String]);
    } else {
        fprintf(stderr, "[probe] freopen fehlgeschlagen fuer %s\n", [logPath UTF8String]);
    }
}

static void add_option(JavaVMOption *options, int *numOptions, NSString *option) {
    if (*numOptions >= kMaxVmOptions) {
        fprintf(stderr, "[probe] keine VM-Optionsslots mehr frei, ignoriere %s\n", [option UTF8String]);
        return;
    }
    options[(*numOptions)++].optionString = strdup([option UTF8String]);
    fprintf(stderr, "[probe] vm-option=%s\n", [option UTF8String]);
}

int main(int argc, char *argv[]) {
    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
    mirror_stdout();

    NSString *resourcePath = [[NSBundle mainBundle] resourcePath];
    NSString *jar = [resourcePath stringByAppendingPathComponent:@"HelloWorld.jar"];
    NSString *classPathOption = [NSString stringWithFormat:@"-Djava.class.path=%@", jar];

    fprintf(stderr, "[probe] bundle=%s\n", [resourcePath UTF8String]);

    JavaVMOption options[kMaxVmOptions] = { { NULL, NULL } };
    int numOptions = 0;
    add_option(options, &numOptions, classPathOption);

    // hs_err landet im Documents-Ordner: das Arbeitsverzeichnis einer iOS-App ist
    // nicht beschreibbar, damit ware ein Crash der VM sonst nirgends nachweisbar.
    if (gDocumentsDir != nil) {
        NSString *errorFile = [gDocumentsDir stringByAppendingPathComponent:@"hs_err_pid%p.log"];
        add_option(options, &numOptions,
                   [NSString stringWithFormat:@"-XX:ErrorFile=%@", errorFile]);
        NSString *mapLog = [gDocumentsDir stringByAppendingPathComponent:@"probe-map.log"];
        add_option(options, &numOptions,
                   [NSString stringWithFormat:@"-Xlog:os+map=trace:file=%@", mapLog]);
    }

    const char *extraOptions = getenv("PROBE_JVM_OPTS");
    if (extraOptions != NULL && extraOptions[0] != '\0') {
        char *copy = strdup(extraOptions);
        char *save = NULL;
        for (char *tok = strtok_r(copy, " \t", &save); tok != NULL; tok = strtok_r(NULL, " \t", &save)) {
            add_option(options, &numOptions, [NSString stringWithUTF8String:tok]);
        }
        free(copy);
    }

    JavaVMInitArgs vm_args = { 0 };
    vm_args.version = JNI_VERSION_1_8;
    vm_args.nOptions = numOptions;
    vm_args.options = options;
    vm_args.ignoreUnrecognized = JNI_FALSE;

    fprintf(stderr, "[probe] loadfunctions\n");
    loadfunctions();

    fprintf(stderr, "[probe] JNI_CreateJavaVM\n");
    JavaVM *jvm;
    JNIEnv *env;
    if (JNI_CreateJavaVM(&jvm, (void **)&env, &vm_args) != JNI_OK) {
        fail("JNI_CreateJavaVM");
    }
    fprintf(stderr, "[probe] VM erzeugt\n");

    jclass cls = (*env)->FindClass(env, "HelloWorld");
    if (cls == NULL) {
        fail("FindClass HelloWorld");
    }
    jmethodID mid = (*env)->GetStaticMethodID(env, cls, "main", "([Ljava/lang/String;)V");
    if (mid == NULL) {
        fail("GetStaticMethodID main");
    }

    jclass strCls = (*env)->FindClass(env, "java/lang/String");
    if (strCls == NULL) {
        fail("FindClass java/lang/String");
    }
    jobjectArray emptyArgs = (*env)->NewObjectArray(env, 0, strCls, NULL);
    if (emptyArgs == NULL) {
        fail("NewObjectArray");
    }

    fprintf(stderr, "[probe] HelloWorld.main aufrufen\n");
    (*env)->CallStaticVoidMethod(env, cls, mid, emptyArgs);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionDescribe(env);
        fail("Exception in HelloWorld.main");
    }

    fflush(stdout);
    fflush(stderr);
    (*jvm)->DestroyJavaVM(jvm);
    fprintf(stderr, "[probe] VM beendet\n");
    return 0;
}
