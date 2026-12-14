#include "march_ffi.h"
#include <webgpu/wgpu.h>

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

march_value march_gpu_spike_vector_add(march_value a, march_value b, march_value shader) {
    march_f32_slice left = march_f32_arr_borrow(a);
    march_f32_slice right = march_f32_arr_borrow(b);
    if (left.len != right.len) return gpu_error("length mismatch");
    if (left.len < 0 || (uint64_t)left.len > UINT32_MAX || (uint64_t)left.len > SIZE_MAX / sizeof(float)) {
        return gpu_error("vector is too large");
    }
    if (left.len == 0) {
        float *unused;
        march_value empty = march_f32_arr_alloc(0, &unused);
        return empty ? march_ok(empty) : gpu_error("could not allocate output");
    }

    /* The private extern accepts a length-prefixed March String. Its raw
     * storage preserves fixture bytes, including embedded NULs. */
    march_slice code = march_str_borrow(shader);
    const uint32_t spirv_magic = 0x07230203;
    if (code.len < 5 * sizeof(uint32_t) || code.len % sizeof(uint32_t) != 0 ||
        code.len / sizeof(uint32_t) > UINT32_MAX ||
        memcmp(code.ptr, &spirv_magic, sizeof(spirv_magic)) != 0) {
        return gpu_error("invalid SPIR-V shader");
    }

    uint32_t *words = malloc(code.len);
    if (!words) return gpu_error("could not allocate shader words");
    /* March byte slices need not have uint32_t alignment. wgpu consumes the
     * copied SPIR-V synchronously, before the aligned storage is released. */
    memcpy(words, code.ptr, code.len);
    size_t size = (size_t)left.len * sizeof(float);
    uint32_t extent = (uint32_t)left.len;
    uint64_t groups = ((uint64_t)left.len + workgroup_size - 1) / workgroup_size;
    const char *error = NULL;
    march_value output = 0;

    WGPUInstance instance = NULL;
    WGPUAdapter adapter = NULL;
    WGPUDevice device = NULL;
    WGPUQueue queue = NULL;
    WGPUShaderModule module = NULL;
    WGPUComputePipeline pipeline = NULL;
    WGPUBindGroupLayout layout = NULL;
    WGPUPipelineLayout pipeline_layout = NULL;
    WGPUBindGroup bindings = NULL;
    WGPUCommandEncoder encoder = NULL;
    WGPUComputePassEncoder pass = NULL;
    WGPUCommandBuffer commands = NULL;
    WGPUBuffer buffers[binding_count] = {NULL};
    WGPUBuffer staging = NULL;
    bool mapped = false;

    WGPUInstanceExtras extras = {
        .chain = { .sType = (WGPUSType)WGPUSType_InstanceExtras },
        .backends = WGPUInstanceBackend_Metal,
    };
    instance = wgpuCreateInstance(&(WGPUInstanceDescriptor){ .nextInChain = &extras.chain });
    if (!instance) { error = "could not create a wgpu instance"; goto cleanup; }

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
        error = "no hardware Metal adapter";
        goto cleanup;
    }
    if (requested_adapter.status != WGPURequestAdapterStatus_Success || !adapter) {
        error = "could not initialize a Metal adapter";
        goto cleanup;
    }
    WGPUAdapterInfo info = WGPU_ADAPTER_INFO_INIT;
    if (wgpuAdapterGetInfo(adapter, &info) != WGPUStatus_Success) {
        error = "could not query adapter info";
        goto cleanup;
    }
    bool metal_hardware = info.backendType == WGPUBackendType_Metal &&
        (info.adapterType == WGPUAdapterType_IntegratedGPU || info.adapterType == WGPUAdapterType_DiscreteGPU);
    if (metal_hardware && info.device.data && info.device.length <= INT32_MAX) {
        fprintf(stderr, "Metal adapter: %.*s\n", (int)info.device.length, info.device.data);
    }
    wgpuAdapterInfoFreeMembers(info);
    if (!metal_hardware) { error = "no hardware Metal adapter"; goto cleanup; }

    struct completion requested_device = {0};
    wgpuAdapterRequestDevice(adapter, NULL, (WGPURequestDeviceCallbackInfo){
        .mode = WGPUCallbackMode_AllowSpontaneous,
        .callback = device_ready,
        .userdata1 = &requested_device,
    });
    wait_for_completion(&requested_device);
    device = requested_device.handle;
    if (requested_device.status != WGPURequestDeviceStatus_Success || !device) {
        error = "could not initialize the Metal device";
        goto cleanup;
    }

    WGPULimits limits = WGPU_LIMITS_INIT;
    if (wgpuDeviceGetLimits(device, &limits) != WGPUStatus_Success ||
        size > limits.maxBufferSize || size > limits.maxStorageBufferBindingSize ||
        binding_count > limits.maxStorageBuffersPerShaderStage ||
        workgroup_size > limits.maxComputeInvocationsPerWorkgroup ||
        workgroup_size > limits.maxComputeWorkgroupSizeX || groups > limits.maxComputeWorkgroupsPerDimension) {
        error = "vector dispatch exceeds Metal device limits";
        goto cleanup;
    }

    WGPUShaderSourceSPIRV source = WGPU_SHADER_SOURCE_SPIRV_INIT;
    source.code = words;
    source.codeSize = (uint32_t)(code.len / sizeof(uint32_t));
    wgpuDevicePushErrorScope(device, WGPUErrorFilter_Validation);
    module = wgpuDeviceCreateShaderModule(device, &(WGPUShaderModuleDescriptor){ .nextInChain = &source.chain });
    if (!validation_passed(device) || !module) { error = "invalid SPIR-V shader"; goto cleanup; }

    queue = wgpuDeviceGetQueue(device);
    wgpuDevicePushErrorScope(device, WGPUErrorFilter_Validation);
    /* Keep one binding layout even if optimization removes an unused input. */
    WGPUBindGroupLayoutEntry layout_entries[binding_count] = {0};
    for (uint32_t i = 0; i < binding_count; i++) {
        layout_entries[i] = (WGPUBindGroupLayoutEntry){
            .binding = i,
            .visibility = WGPUShaderStage_Compute,
            .buffer.type = i == output_binding ? WGPUBufferBindingType_Storage : WGPUBufferBindingType_ReadOnlyStorage,
        };
    }
    layout = wgpuDeviceCreateBindGroupLayout(device, &(WGPUBindGroupLayoutDescriptor){
        .entryCount = binding_count, .entries = layout_entries,
    });
    pipeline_layout = wgpuDeviceCreatePipelineLayout(device, &(WGPUPipelineLayoutDescriptor){
        .bindGroupLayoutCount = 1, .bindGroupLayouts = &layout,
    });
    pipeline = wgpuDeviceCreateComputePipeline(device, &(WGPUComputePipelineDescriptor){
        .layout = pipeline_layout,
        .compute = { .module = module, .entryPoint = { "main", 4 } },
    });
    if (!validation_passed(device) || !layout || !pipeline_layout || !pipeline) {
        error = "could not create the vector-add pipeline";
        goto cleanup;
    }

    wgpuDevicePushErrorScope(device, WGPUErrorFilter_Validation);
    WGPUBindGroupEntry entries[binding_count] = {0};
    for (uint32_t i = 0; i < binding_count; i++) {
        WGPUBufferUsage usage = i == output_binding ? WGPUBufferUsage_CopySrc : WGPUBufferUsage_CopyDst;
        size_t buffer_size = i == extent_binding ? sizeof(extent) : size;
        buffers[i] = wgpuDeviceCreateBuffer(device, &(WGPUBufferDescriptor){
            .size = buffer_size, .usage = WGPUBufferUsage_Storage | usage,
        });
        entries[i] = (WGPUBindGroupEntry){ .binding = i, .buffer = buffers[i], .size = buffer_size };
    }
    staging = wgpuDeviceCreateBuffer(device, &(WGPUBufferDescriptor){
        .size = size, .usage = WGPUBufferUsage_CopyDst | WGPUBufferUsage_MapRead,
    });
    bindings = wgpuDeviceCreateBindGroup(device, &(WGPUBindGroupDescriptor){
        .layout = layout, .entryCount = binding_count, .entries = entries,
    });
    encoder = wgpuDeviceCreateCommandEncoder(device, NULL);
    pass = wgpuCommandEncoderBeginComputePass(encoder, NULL);
    wgpuComputePassEncoderSetPipeline(pass, pipeline);
    wgpuComputePassEncoderSetBindGroup(pass, 0, bindings, 0, NULL);
    wgpuComputePassEncoderDispatchWorkgroups(pass, (uint32_t)groups, 1, 1);
    wgpuComputePassEncoderEnd(pass);
    wgpuCommandEncoderCopyBufferToBuffer(encoder, buffers[output_binding], 0, staging, 0, size);
    commands = wgpuCommandEncoderFinish(encoder, NULL);

    /* Queue writes consume the borrowed input bytes before returning. March
     * retains both array arguments until this blocking extern completes. */
    wgpuQueueWriteBuffer(queue, buffers[0], 0, left.ptr, size);
    wgpuQueueWriteBuffer(queue, buffers[1], 0, right.ptr, size);
    wgpuQueueWriteBuffer(queue, buffers[extent_binding], 0, &extent, sizeof(extent));
    wgpuQueueSubmit(queue, 1, &commands);
    if (!validation_passed(device)) { error = "vector-add dispatch failed validation"; goto cleanup; }

    struct completion readback = {0};
    wgpuBufferMapAsync(staging, WGPUMapMode_Read, 0, size, (WGPUBufferMapCallbackInfo){
        .mode = WGPUCallbackMode_AllowSpontaneous,
        .callback = buffer_mapped,
        .userdata1 = &readback,
    });
    wgpuDevicePoll(device, true, NULL);
    wait_for_completion(&readback);
    if (readback.status != WGPUMapAsyncStatus_Success) { error = "GPU readback failed"; goto cleanup; }
    mapped = true;
    const void *bytes = wgpuBufferGetConstMappedRange(staging, 0, size);
    if (!bytes) { error = "GPU readback has no mapped range"; goto cleanup; }
    float *values;
    output = march_f32_arr_alloc(left.len, &values);
    if (!output) { error = "could not allocate output"; goto cleanup; }
    memcpy(values, bytes, size);

cleanup:
    if (mapped) wgpuBufferUnmap(staging);
    if (commands) wgpuCommandBufferRelease(commands);
    if (pass) wgpuComputePassEncoderRelease(pass);
    if (encoder) wgpuCommandEncoderRelease(encoder);
    if (bindings) wgpuBindGroupRelease(bindings);
    if (pipeline) wgpuComputePipelineRelease(pipeline);
    if (pipeline_layout) wgpuPipelineLayoutRelease(pipeline_layout);
    if (layout) wgpuBindGroupLayoutRelease(layout);
    if (module) wgpuShaderModuleRelease(module);
    if (staging) wgpuBufferRelease(staging);
    for (size_t i = 0; i < binding_count; i++) {
        if (buffers[i]) wgpuBufferRelease(buffers[i]);
    }
    if (queue) wgpuQueueRelease(queue);
    if (device) wgpuDeviceRelease(device);
    if (adapter) wgpuAdapterRelease(adapter);
    if (instance) wgpuInstanceRelease(instance);
    free(words);
    return error ? gpu_error(error) : march_ok(output);
}
