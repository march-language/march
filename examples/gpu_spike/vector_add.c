#include "march_ffi.h"
#include <webgpu/wgpu.h>

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { workgroup_size = 64, output_binding = 2, extent_binding = 3, binding_count = 4 };

struct completion {
    atomic_bool done;
    unsigned status;
    void *handle;
};

/* A callback can run on a wgpu thread. Publish its fields before waking the
 * waiting worker. The caller keeps the completion alive until publication. */
static void finish(struct completion *completion, unsigned status, void *handle) {
    completion->status = status;
    completion->handle = handle;
    atomic_store_explicit(&completion->done, true, memory_order_release);
}

static void wait_for_completion(struct completion *completion) {
    const struct timespec pause = { .tv_nsec = 1000000 };
    while (!atomic_load_explicit(&completion->done, memory_order_acquire)) {
        nanosleep(&pause, NULL);
    }
}

static void adapter_ready(WGPURequestAdapterStatus status, WGPUAdapter adapter,
                          WGPUStringView message, void *data, void *unused) {
    (void)message;
    (void)unused;
    finish(data, status, adapter);
}

static void device_ready(WGPURequestDeviceStatus status, WGPUDevice device,
                         WGPUStringView message, void *data, void *unused) {
    (void)message;
    (void)unused;
    finish(data, status, device);
}

static void buffer_mapped(WGPUMapAsyncStatus status, WGPUStringView message,
                          void *data, void *unused) {
    (void)message;
    (void)unused;
    finish(data, status, NULL);
}

static void error_scope_popped(WGPUPopErrorScopeStatus status, WGPUErrorType type,
                               WGPUStringView message, void *data, void *unused) {
    (void)unused;
    bool failed = status != WGPUPopErrorScopeStatus_Success || type != WGPUErrorType_NoError;
    if (failed && message.data && message.length <= INT32_MAX) {
        fprintf(stderr, "wgpu validation: %.*s\n", (int)message.length, message.data);
    }
    finish(data, failed, NULL);
}

static bool validation_passed(WGPUDevice device) {
    struct completion result = {0};
    wgpuDevicePopErrorScope(device, (WGPUPopErrorScopeCallbackInfo){
        .mode = WGPUCallbackMode_AllowSpontaneous,
        .callback = error_scope_popped,
        .userdata1 = &result,
    });
    wait_for_completion(&result);
    return result.status == 0;
}

static march_value gpu_error(const char *message) {
    return march_err(march_str_new((const uint8_t *)message, strlen(message)));
}


struct metal_device {
    atomic_uint refs;
    atomic_uint outstanding;
    atomic_bool lost;
    /* wgpu-native v29 shares the error scope stack across threads on a device. */
    pthread_mutex_t commands;
    WGPUDevice handle;
    WGPUQueue queue;
    WGPUBindGroupLayout layout;
    WGPUComputePipeline pipeline;
    WGPULimits limits;
};

struct metal_buffer {
    struct metal_device *device;
    WGPUBuffer handle;
    uint32_t length;
};

struct metal_flight {
    _Atomic(struct metal_buffer *) output;
    WGPUSubmissionIndex index;
};

static void release_device(void *data) {
    struct metal_device *device = data;
    if (atomic_fetch_sub(&device->refs, 1) != 1) return;
    if (device->pipeline) wgpuComputePipelineRelease(device->pipeline);
    if (device->layout) wgpuBindGroupLayoutRelease(device->layout);
    if (device->queue) wgpuQueueRelease(device->queue);
    if (device->handle) wgpuDeviceRelease(device->handle);
    pthread_mutex_destroy(&device->commands);
    free(device);
}

static void release_buffer(void *data) {
    struct metal_buffer *buffer = data;
    wgpuBufferRelease(buffer->handle);
    release_device(buffer->device);
    free(buffer);
}

static struct metal_buffer *claim_output(struct metal_flight *flight) {
    struct metal_buffer *output = atomic_exchange(&flight->output, NULL);
    if (output) atomic_fetch_sub(&output->device->outstanding, 1);
    return output;
}

static void release_flight(void *data) {
    struct metal_flight *flight = data;
    struct metal_buffer *output = claim_output(flight);
    if (output) release_buffer(output);
    free(flight);
}

static int32_t device_type, buffer_type, flight_type;
static pthread_once_t resource_types = PTHREAD_ONCE_INIT;

static void register_resource_types(void) {
    device_type = march_resource_type("MetalSpike.Device", release_device);
    buffer_type = march_resource_type("MetalSpike.Buffer", release_buffer);
    flight_type = march_resource_type("MetalSpike.Flight", release_flight);
}

static void device_lost(WGPUDevice const *handle, WGPUDeviceLostReason reason,
                        WGPUStringView message, void *data, void *unused) {
    (void)handle;
    (void)reason;
    (void)message;
    (void)unused;
    struct metal_device *device = data;
    atomic_store(&device->lost, true);
}

static void push_error_scopes(WGPUDevice device) {
    wgpuDevicePushErrorScope(device, WGPUErrorFilter_OutOfMemory);
    wgpuDevicePushErrorScope(device, WGPUErrorFilter_Validation);
}

static bool pop_error_scopes(WGPUDevice device) {
    bool valid = validation_passed(device);
    bool allocated = validation_passed(device);
    return valid && allocated;
}

static struct metal_device *open_device(march_slice code, const char **error) {
    /* March byte slices need not be aligned. wgpu consumes the copied
     * SPIR-V synchronously, before the aligned storage is released. */
    const uint32_t spirv_magic = 0x07230203;
    if (code.len < 5 * sizeof(uint32_t) || code.len % sizeof(uint32_t) != 0 ||
        code.len / sizeof(uint32_t) > UINT32_MAX ||
        memcmp(code.ptr, &spirv_magic, sizeof(spirv_magic)) != 0) {
        *error = "invalid SPIR-V shader";
        return NULL;
    }
    uint32_t *words = malloc(code.len);
    struct metal_device *result = calloc(1, sizeof(*result));
    if (!words || !result || pthread_mutex_init(&result->commands, NULL) != 0) {
        free(words);
        free(result);
        *error = "could not allocate Metal device";
        return NULL;
    }
    atomic_init(&result->refs, 1);
    atomic_init(&result->outstanding, 0);
    atomic_init(&result->lost, false);
    memcpy(words, code.ptr, code.len);

    WGPUAdapter adapter = NULL;
    WGPUShaderModule module = NULL;
    WGPUPipelineLayout pipeline_layout = NULL;
    WGPUInstanceExtras extras = {
        .chain = { .sType = (WGPUSType)WGPUSType_InstanceExtras },
        .backends = WGPUInstanceBackend_Metal,
    };
    WGPUInstance instance = wgpuCreateInstance(&(WGPUInstanceDescriptor){ .nextInChain = &extras.chain });
    if (!instance) { *error = "could not create a wgpu instance"; goto cleanup; }

    struct completion requested_adapter = {0};
    wgpuInstanceRequestAdapter(instance, &(WGPURequestAdapterOptions){
        .featureLevel = WGPUFeatureLevel_Core,
        .backendType = WGPUBackendType_Metal,
    }, (WGPURequestAdapterCallbackInfo){
        .mode = WGPUCallbackMode_AllowSpontaneous,
        .callback = adapter_ready,
        .userdata1 = &requested_adapter,
    });
    wait_for_completion(&requested_adapter);
    adapter = requested_adapter.handle;
    if (requested_adapter.status == WGPURequestAdapterStatus_Unavailable) {
        *error = "no hardware Metal adapter";
        goto cleanup;
    }
    if (requested_adapter.status != WGPURequestAdapterStatus_Success || !adapter) {
        *error = "could not initialize a Metal adapter";
        goto cleanup;
    }
    WGPUAdapterInfo info = WGPU_ADAPTER_INFO_INIT;
    if (wgpuAdapterGetInfo(adapter, &info) != WGPUStatus_Success) {
        *error = "could not query adapter info";
        goto cleanup;
    }
    bool metal_hardware = info.backendType == WGPUBackendType_Metal &&
        (info.adapterType == WGPUAdapterType_IntegratedGPU || info.adapterType == WGPUAdapterType_DiscreteGPU);
    if (metal_hardware && info.device.data && info.device.length <= INT32_MAX) {
        fprintf(stderr, "Metal adapter: %.*s\n", (int)info.device.length, info.device.data);
    }
    wgpuAdapterInfoFreeMembers(info);
    if (!metal_hardware) { *error = "no hardware Metal adapter"; goto cleanup; }

    WGPUDeviceDescriptor descriptor = WGPU_DEVICE_DESCRIPTOR_INIT;
    descriptor.deviceLostCallbackInfo = (WGPUDeviceLostCallbackInfo){
        .mode = WGPUCallbackMode_AllowSpontaneous,
        .callback = device_lost,
        .userdata1 = result,
    };
    struct completion requested_device = {0};
    wgpuAdapterRequestDevice(adapter, &descriptor, (WGPURequestDeviceCallbackInfo){
        .mode = WGPUCallbackMode_AllowSpontaneous,
        .callback = device_ready,
        .userdata1 = &requested_device,
    });
    wait_for_completion(&requested_device);
    WGPUDevice device = requested_device.handle;
    result->handle = device;
    if (requested_device.status != WGPURequestDeviceStatus_Success || !device) {
        *error = "could not initialize the Metal device";
        goto cleanup;
    }

    result->limits = (WGPULimits)WGPU_LIMITS_INIT;
    if (wgpuDeviceGetLimits(device, &result->limits) != WGPUStatus_Success ||
        binding_count > result->limits.maxStorageBuffersPerShaderStage ||
        workgroup_size > result->limits.maxComputeInvocationsPerWorkgroup ||
        workgroup_size > result->limits.maxComputeWorkgroupSizeX) {
        *error = "vector dispatch exceeds Metal device limits";
        goto cleanup;
    }

    WGPUShaderSourceSPIRV source = WGPU_SHADER_SOURCE_SPIRV_INIT;
    source.code = words;
    source.codeSize = (uint32_t)(code.len / sizeof(uint32_t));
    push_error_scopes(device);
    module = wgpuDeviceCreateShaderModule(device, &(WGPUShaderModuleDescriptor){ .nextInChain = &source.chain });
    if (!pop_error_scopes(device) || !module) { *error = "invalid SPIR-V shader"; goto cleanup; }

    result->queue = wgpuDeviceGetQueue(device);
    push_error_scopes(device);
    /* Keep one binding layout even if optimization removes an unused input. */
    WGPUBindGroupLayoutEntry layout_entries[binding_count] = {0};
    for (uint32_t i = 0; i < binding_count; i++) {
        layout_entries[i] = (WGPUBindGroupLayoutEntry){
            .binding = i,
            .visibility = WGPUShaderStage_Compute,
            .buffer.type = i == output_binding ? WGPUBufferBindingType_Storage : WGPUBufferBindingType_ReadOnlyStorage,
        };
    }
    result->layout = wgpuDeviceCreateBindGroupLayout(device, &(WGPUBindGroupLayoutDescriptor){
        .entryCount = binding_count, .entries = layout_entries,
    });
    pipeline_layout = wgpuDeviceCreatePipelineLayout(device, &(WGPUPipelineLayoutDescriptor){
        .bindGroupLayoutCount = 1, .bindGroupLayouts = &result->layout,
    });
    result->pipeline = wgpuDeviceCreateComputePipeline(device, &(WGPUComputePipelineDescriptor){
        .layout = pipeline_layout,
        .compute = { .module = module, .entryPoint = { "main", 4 } },
    });
    if (!pop_error_scopes(device) || !result->queue || !result->layout || !pipeline_layout || !result->pipeline) {
        *error = "could not create the vector-add pipeline";
    }

cleanup:
    if (pipeline_layout) wgpuPipelineLayoutRelease(pipeline_layout);
    if (module) wgpuShaderModuleRelease(module);
    if (adapter) wgpuAdapterRelease(adapter);
    if (instance) wgpuInstanceRelease(instance);
    free(words);
    if (atomic_load(&result->lost)) *error = "Metal device lost";
    if (*error) {
        release_device(result);
        return NULL;
    }
    return result;
}

/* Empty arrays bind a single FP32 slot, but dispatch zero workgroups. */
static size_t storage_size(uint32_t length) {
    return (size_t)(length ? length : 1) * sizeof(float);
}

static bool valid_length(int64_t length) {
    return length >= 0 && (uint64_t)length <= UINT32_MAX && (uint64_t)length <= SIZE_MAX / sizeof(float);
}

/* Call under commands. Some wgpu errors produce an invalid buffer handle,
 * so check the scope before attempting to get its mapped range. */
static WGPUBuffer create_storage(struct metal_device *device, size_t size, const void *input) {
    if (atomic_load(&device->lost)) return NULL;
    WGPUDevice handle = device->handle;
    push_error_scopes(handle);
    WGPUBuffer buffer = wgpuDeviceCreateBuffer(handle, &(WGPUBufferDescriptor){
        .size = size,
        .usage = WGPUBufferUsage_Storage | WGPUBufferUsage_CopySrc,
        .mappedAtCreation = input != NULL,
    });
    if (!pop_error_scopes(handle) || atomic_load(&device->lost)) {
        if (buffer) wgpuBufferRelease(buffer);
        return NULL;
    }
    if (!buffer || !input) return buffer;
    void *bytes = wgpuBufferGetMappedRange(buffer, 0, size);
    if (bytes) memcpy(bytes, input, size);
    push_error_scopes(handle);
    wgpuBufferUnmap(buffer);
    if (!pop_error_scopes(handle) || !bytes || atomic_load(&device->lost)) {
        wgpuBufferRelease(buffer);
        return NULL;
    }
    return buffer;
}

static struct metal_buffer *upload(struct metal_device *device, march_f32_slice values, const char **error) {
    if (!valid_length(values.len)) { *error = "vector is too large"; return NULL; }
    uint32_t length = (uint32_t)values.len;
    size_t size = storage_size(length);
    if (size > device->limits.maxBufferSize || size > device->limits.maxStorageBufferBindingSize) {
        *error = "vector exceeds Metal device buffer limits";
        return NULL;
    }
    struct metal_buffer *buffer = malloc(sizeof(*buffer));
    if (!buffer) { *error = "could not allocate buffer handle"; return NULL; }

    pthread_mutex_lock(&device->commands);
    WGPUBuffer handle = create_storage(device, size, length ? values.ptr : NULL);
    pthread_mutex_unlock(&device->commands);

    bool lost = atomic_load(&device->lost);
    if (!handle || lost) {
        if (handle) wgpuBufferRelease(handle);
        free(buffer);
        *error = lost ? "Metal device lost" : "GPU upload failed";
        return NULL;
    }
    atomic_fetch_add(&device->refs, 1);
    *buffer = (struct metal_buffer){ .device = device, .handle = handle, .length = length };
    return buffer;
}

/* The queue keeps the encoded resources alive after the caller releases
 * its handles. The returned Flight owns the only output reference March can take. */
static struct metal_flight *submit(struct metal_device *device, struct metal_buffer *left,
                                    struct metal_buffer *right, const char **error) {
    if (left->device != device || right->device != device) {
        *error = "buffer belongs to another Metal device";
        return NULL;
    }
    if (left->length != right->length) { *error = "length mismatch"; return NULL; }
    uint32_t length = left->length;
    size_t size = storage_size(length);
    uint32_t groups = (uint32_t)(((uint64_t)length + workgroup_size - 1) / workgroup_size);
    if (groups > device->limits.maxComputeWorkgroupsPerDimension) {
        *error = "vector dispatch exceeds Metal device limits";
        return NULL;
    }

    struct metal_flight *flight = malloc(sizeof(*flight));
    struct metal_buffer *output = malloc(sizeof(*output));
    if (!flight || !output) {
        free(flight);
        free(output);
        *error = "could not allocate submission handles";
        return NULL;
    }

    WGPUDevice handle = device->handle;
    pthread_mutex_lock(&device->commands);
    WGPUBuffer result = create_storage(device, size, NULL);
    WGPUBuffer extent = result ? create_storage(device, sizeof(length), &length) : NULL;
    push_error_scopes(handle);
    WGPUBindGroupEntry entries[binding_count] = {
        { .binding = 0, .buffer = left->handle, .size = size },
        { .binding = 1, .buffer = right->handle, .size = size },
        { .binding = output_binding, .buffer = result, .size = size },
        { .binding = extent_binding, .buffer = extent, .size = sizeof(length) },
    };
    WGPUBindGroup bindings = NULL;
    WGPUCommandEncoder encoder = NULL;
    WGPUComputePassEncoder pass = NULL;
    WGPUCommandBuffer commands = NULL;
    if (result && extent) {
        bindings = wgpuDeviceCreateBindGroup(handle, &(WGPUBindGroupDescriptor){
            .layout = device->layout, .entryCount = binding_count, .entries = entries,
        });
        encoder = wgpuDeviceCreateCommandEncoder(handle, NULL);
        if (bindings && encoder) {
            pass = wgpuCommandEncoderBeginComputePass(encoder, NULL);
            if (pass) {
                wgpuComputePassEncoderSetPipeline(pass, device->pipeline);
                wgpuComputePassEncoderSetBindGroup(pass, 0, bindings, 0, NULL);
                wgpuComputePassEncoderDispatchWorkgroups(pass, groups, 1, 1);
                wgpuComputePassEncoderEnd(pass);
                commands = wgpuCommandEncoderFinish(encoder, NULL);
            }
        }
    }
    bool valid = pop_error_scopes(handle);
    if (atomic_load(&device->lost)) {
        *error = "Metal device lost";
    } else if (valid && commands) {
        flight->index = wgpuQueueSubmitForIndex(device->queue, 1, &commands);
    } else {
        *error = "vector-add dispatch failed validation";
    }
    pthread_mutex_unlock(&device->commands);

    if (commands) wgpuCommandBufferRelease(commands);
    if (pass) wgpuComputePassEncoderRelease(pass);
    if (encoder) wgpuCommandEncoderRelease(encoder);
    if (bindings) wgpuBindGroupRelease(bindings);
    if (extent) wgpuBufferRelease(extent);
    if (*error) {
        if (result) wgpuBufferRelease(result);
        free(output);
        free(flight);
        return NULL;
    }
    atomic_fetch_add(&device->refs, 1);
    *output = (struct metal_buffer){ .device = device, .handle = result, .length = length };
    atomic_init(&flight->output, output);
    atomic_fetch_add(&device->outstanding, 1);
    return flight;
}

static struct metal_buffer *await(struct metal_flight *flight, const char **error) {
    struct metal_buffer *output = claim_output(flight);
    if (!output) { *error = "submission already consumed"; return NULL; }
    struct metal_device *device = output->device;
    if (!atomic_load(&device->lost)) {
        wgpuDevicePoll(device->handle, true, &flight->index);
    }
    if (atomic_load(&device->lost)) {
        release_buffer(output);
        *error = "Metal device lost";
        return NULL;
    }
    return output;
}

static march_value readback(struct metal_buffer *buffer) {
    struct metal_device *device = buffer->device;
    if (atomic_load(&device->lost)) return gpu_error("Metal device lost");
    if (buffer->length == 0) {
        float *unused;
        march_value empty = march_f32_arr_alloc(0, &unused);
        return empty ? march_ok(empty) : gpu_error("could not allocate output");
    }

    size_t size = storage_size(buffer->length);
    WGPUDevice handle = device->handle;
    pthread_mutex_lock(&device->commands);
    push_error_scopes(handle);
    WGPUBuffer staging = wgpuDeviceCreateBuffer(handle, &(WGPUBufferDescriptor){
        .size = size, .usage = WGPUBufferUsage_CopyDst | WGPUBufferUsage_MapRead,
    });
    WGPUCommandEncoder encoder = wgpuDeviceCreateCommandEncoder(handle, NULL);
    WGPUCommandBuffer commands = NULL;
    if (staging && encoder) {
        wgpuCommandEncoderCopyBufferToBuffer(encoder, buffer->handle, 0, staging, 0, size);
        commands = wgpuCommandEncoderFinish(encoder, NULL);
    }
    bool valid = pop_error_scopes(handle);
    bool submitted = valid && commands && !atomic_load(&device->lost);
    WGPUSubmissionIndex index = 0;
    if (submitted) index = wgpuQueueSubmitForIndex(device->queue, 1, &commands);
    pthread_mutex_unlock(&device->commands);

    if (commands) wgpuCommandBufferRelease(commands);
    if (encoder) wgpuCommandEncoderRelease(encoder);
    march_value output = 0;
    const char *error = "GPU readback failed";
    if (submitted) {
        struct completion mapped = {0};
        wgpuBufferMapAsync(staging, WGPUMapMode_Read, 0, size, (WGPUBufferMapCallbackInfo){
            .mode = WGPUCallbackMode_AllowSpontaneous,
            .callback = buffer_mapped,
            .userdata1 = &mapped,
        });
        wgpuDevicePoll(handle, true, &index);
        wait_for_completion(&mapped);
        if (mapped.status == WGPUMapAsyncStatus_Success) {
            const void *bytes = wgpuBufferGetConstMappedRange(staging, 0, size);
            if (bytes) {
                float *values;
                output = march_f32_arr_alloc(buffer->length, &values);
                if (output) memcpy(values, bytes, size);
                else error = "could not allocate output";
            }
            wgpuBufferUnmap(staging);
        }
    }
    if (staging) wgpuBufferRelease(staging);
    if (atomic_load(&device->lost)) {
        if (output) march_drop(output);
        return gpu_error("Metal device lost");
    }
    if (output) return march_ok(output);
    return gpu_error(error);
}

march_value march_gpu_metal_open(march_value shader) {
    pthread_once(&resource_types, register_resource_types);
    /* The private extern's length-prefixed String preserves embedded NULs. */
    const char *error = NULL;
    struct metal_device *device = open_device(march_str_borrow(shader), &error);
    return device ? march_ok(march_resource_new(device_type, device)) : gpu_error(error);
}

march_value march_gpu_metal_upload(march_value raw_device, march_value input) {
    const char *error = NULL;
    struct metal_device *device = march_resource_get(raw_device, device_type);
    struct metal_buffer *buffer = upload(device, march_f32_arr_borrow(input), &error);
    return buffer ? march_ok(march_resource_new(buffer_type, buffer)) : gpu_error(error);
}

march_value march_gpu_metal_submit(march_value raw_device, march_value raw_left, march_value raw_right) {
    const char *error = NULL;
    struct metal_device *device = march_resource_get(raw_device, device_type);
    struct metal_buffer *left = march_resource_get(raw_left, buffer_type);
    struct metal_buffer *right = march_resource_get(raw_right, buffer_type);
    struct metal_flight *flight = submit(device, left, right, &error);
    march_drop(raw_left);
    march_drop(raw_right);
    return flight ? march_ok(march_resource_new(flight_type, flight)) : gpu_error(error);
}

march_value march_gpu_metal_await(march_value raw_flight) {
    const char *error = NULL;
    struct metal_flight *flight = march_resource_get(raw_flight, flight_type);
    struct metal_buffer *output = await(flight, &error);
    march_drop(raw_flight);
    return output ? march_ok(march_resource_new(buffer_type, output)) : gpu_error(error);
}

march_value march_gpu_metal_readback(march_value raw_buffer) {
    march_value result = readback(march_resource_get(raw_buffer, buffer_type));
    march_drop(raw_buffer);
    return result;
}

void march_gpu_metal_discard(march_value raw_buffer) {
    march_drop(raw_buffer);
}

void march_gpu_metal_cancel(march_value raw_flight) {
    struct metal_flight *flight = march_resource_get(raw_flight, flight_type);
    struct metal_buffer *output = claim_output(flight);
    if (output) release_buffer(output);
    march_drop(raw_flight);
}

int64_t march_gpu_metal_outstanding(march_value raw_device) {
    struct metal_device *device = march_resource_get(raw_device, device_type);
    return atomic_load(&device->outstanding);
}

march_value march_gpu_spike_vector_add(march_value a, march_value b, march_value shader) {
    march_f32_slice left = march_f32_arr_borrow(a);
    march_f32_slice right = march_f32_arr_borrow(b);
    if (left.len != right.len) return gpu_error("length mismatch");
    if (!valid_length(left.len)) return gpu_error("vector is too large");
    if (left.len == 0) {
        float *unused;
        march_value empty = march_f32_arr_alloc(0, &unused);
        return empty ? march_ok(empty) : gpu_error("could not allocate output");
    }

    const char *error = NULL;
    struct metal_device *device = open_device(march_str_borrow(shader), &error);
    if (!device) return gpu_error(error);
    struct metal_buffer *input_a = upload(device, left, &error);
    struct metal_buffer *input_b = input_a ? upload(device, right, &error) : NULL;
    struct metal_flight *flight = input_b ? submit(device, input_a, input_b, &error) : NULL;
    if (input_a) release_buffer(input_a);
    if (input_b) release_buffer(input_b);
    struct metal_buffer *output = flight ? await(flight, &error) : NULL;
    if (flight) release_flight(flight);
    march_value result = output ? readback(output) : gpu_error(error);
    if (output) release_buffer(output);
    release_device(device);
    return result;
}
