#ifndef RUNNER_DESKTOP_HOST_RAII_H_
#define RUNNER_DESKTOP_HOST_RAII_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

namespace bistre_linux {

// Owning RAII guard for any GObject-derived handle (FlMethodCall, GtkNativeDialog, etc.).
template <typename T>
class ScopedGObject {
 public:
  explicit ScopedGObject(T* ptr = nullptr) : ptr_(ptr) {}
  ~ScopedGObject() { reset(); }

  ScopedGObject(const ScopedGObject&) = delete;
  ScopedGObject& operator=(const ScopedGObject&) = delete;

  ScopedGObject(ScopedGObject&& other) noexcept : ptr_(other.ptr_) {
    other.ptr_ = nullptr;
  }

  ScopedGObject& operator=(ScopedGObject&& other) noexcept {
    if (this != &other) {
      reset(other.release());
    }
    return *this;
  }

  T* get() const { return ptr_; }
  explicit operator bool() const { return ptr_ != nullptr; }

  T* release() {
    T* out = ptr_;
    ptr_ = nullptr;
    return out;
  }

  void reset(T* next = nullptr) {
    if (ptr_ != nullptr) {
      g_object_unref(ptr_);
    }
    ptr_ = next;
  }

 private:
  T* ptr_;
};

// Owning RAII guard for GLib GError pointers.
class ScopedGError {
 public:
  ScopedGError() = default;
  ~ScopedGError() { reset(); }

  ScopedGError(const ScopedGError&) = delete;
  ScopedGError& operator=(const ScopedGError&) = delete;

  GError** out() {
    reset();
    return &err_;
  }

  const GError* get() const { return err_; }
  const gchar* message_or(const gchar* fallback) const {
    return (err_ != nullptr && err_->message != nullptr) ? err_->message : fallback;
  }

  void reset() { g_clear_error(&err_); }

 private:
  GError* err_ = nullptr;
};

// Owning RAII guard for g_malloc-allocated buffers freed with g_free.
template <typename T>
class ScopedGFree {
 public:
  explicit ScopedGFree(T* ptr = nullptr) : ptr_(ptr) {}
  ~ScopedGFree() { reset(); }

  ScopedGFree(const ScopedGFree&) = delete;
  ScopedGFree& operator=(const ScopedGFree&) = delete;

  T* get() const { return ptr_; }
  explicit operator bool() const { return ptr_ != nullptr; }

  void reset(T* next = nullptr) {
    if (ptr_ != nullptr) {
      g_free(ptr_);
    }
    ptr_ = next;
  }

 private:
  T* ptr_;
};

// Owning RAII guard for NULL-terminated gchar** string arrays freed with g_strfreev.
class ScopedGStrv {
 public:
  explicit ScopedGStrv(gchar** ptr = nullptr) : ptr_(ptr) {}
  ~ScopedGStrv() { reset(); }

  ScopedGStrv(const ScopedGStrv&) = delete;
  ScopedGStrv& operator=(const ScopedGStrv&) = delete;

  gchar** get() const { return ptr_; }
  explicit operator bool() const { return ptr_ != nullptr; }

  void reset(gchar** next = nullptr) {
    if (ptr_ != nullptr) {
      g_strfreev(ptr_);
    }
    ptr_ = next;
  }

 private:
  gchar** ptr_;
};

// Looks up a string property from an FlValue map; returns nullptr if missing or wrong type.
inline const gchar* lookup_optional_string(FlValue* args, const gchar* key) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return nullptr;
  }
  FlValue* value = fl_value_lookup_string(args, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_STRING) {
    return nullptr;
  }
  return fl_value_get_string(value);
}

inline const gchar* lookup_string_or_empty(FlValue* args, const gchar* key) {
  const gchar* value = lookup_optional_string(args, key);
  return value != nullptr ? value : "";
}

inline FlMethodResponse* make_host_error(const gchar* code, const gchar* message) {
  return FL_METHOD_RESPONSE(fl_method_error_response_new(code, message, nullptr));
}

inline FlMethodResponse* make_bool_success(gboolean value) {
  g_autoptr(FlValue) result = fl_value_new_bool(value);
  return FL_METHOD_RESPONSE(fl_method_success_response_new(result));
}

}  // namespace bistre_linux

#endif  // RUNNER_DESKTOP_HOST_RAII_H_
