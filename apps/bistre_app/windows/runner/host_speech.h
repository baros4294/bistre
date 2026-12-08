#ifndef RUNNER_HOST_SPEECH_H_
#define RUNNER_HOST_SPEECH_H_

#include <windows.h>

#include <string>

// Listens on the default microphone with the SAPI dictation grammar until one phrase is heard,
// `cancel` is set, or 12 s pass; returns the words heard or a `__bistre_status:<code>` sentinel.
// Runs on its own detached worker thread with its own COM apartment and cancels without blocking.
std::wstring DictateOnce(HANDLE cancel);

#endif  // RUNNER_HOST_SPEECH_H_
