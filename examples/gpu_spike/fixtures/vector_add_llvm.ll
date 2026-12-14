; Standalone compiler probe for the three storage bindings in vector_add.march.
; The fixture has exactly 65 elements, exercising one partial workgroup.
@left_name = private constant [5 x i8] c"left\00"
@right_name = private constant [6 x i8] c"right\00"
@output_name = private constant [7 x i8] c"output\00"

define void @main() "hlsl.numthreads"="64,1,1" "hlsl.shader"="compute" {
entry:
  %i = call i32 @llvm.spv.thread.id.i32(i32 0)
  %in_bounds = icmp ult i32 %i, 65
  br i1 %in_bounds, label %add, label %exit

add:
  %left = call target("spirv.VulkanBuffer", [0 x float], 12, 0) @llvm.spv.resource.handlefrombinding.tspirv.VulkanBuffer_a0f32_12_0t(i32 0, i32 0, i32 1, i32 0, ptr @left_name)
  %right = call target("spirv.VulkanBuffer", [0 x float], 12, 0) @llvm.spv.resource.handlefrombinding.tspirv.VulkanBuffer_a0f32_12_0t(i32 0, i32 1, i32 1, i32 0, ptr @right_name)
  %output = call target("spirv.VulkanBuffer", [0 x float], 12, 1) @llvm.spv.resource.handlefrombinding.tspirv.VulkanBuffer_a0f32_12_1t(i32 0, i32 2, i32 1, i32 0, ptr @output_name)
  %a_ptr = call ptr addrspace(11) @llvm.spv.resource.getpointer.p11.tspirv.VulkanBuffer_a0f32_12_0t(target("spirv.VulkanBuffer", [0 x float], 12, 0) %left, i32 %i)
  %b_ptr = call ptr addrspace(11) @llvm.spv.resource.getpointer.p11.tspirv.VulkanBuffer_a0f32_12_0t(target("spirv.VulkanBuffer", [0 x float], 12, 0) %right, i32 %i)
  %out_ptr = call ptr addrspace(11) @llvm.spv.resource.getpointer.p11.tspirv.VulkanBuffer_a0f32_12_1t(target("spirv.VulkanBuffer", [0 x float], 12, 1) %output, i32 %i)
  %a = load float, ptr addrspace(11) %a_ptr, align 4
  %b = load float, ptr addrspace(11) %b_ptr, align 4
  %sum = fadd float %a, %b
  store float %sum, ptr addrspace(11) %out_ptr, align 4
  br label %exit

exit:
  ret void
}

declare i32 @llvm.spv.thread.id.i32(i32)
declare target("spirv.VulkanBuffer", [0 x float], 12, 0) @llvm.spv.resource.handlefrombinding.tspirv.VulkanBuffer_a0f32_12_0t(i32, i32, i32, i32, ptr)
declare target("spirv.VulkanBuffer", [0 x float], 12, 1) @llvm.spv.resource.handlefrombinding.tspirv.VulkanBuffer_a0f32_12_1t(i32, i32, i32, i32, ptr)
declare ptr addrspace(11) @llvm.spv.resource.getpointer.p11.tspirv.VulkanBuffer_a0f32_12_0t(target("spirv.VulkanBuffer", [0 x float], 12, 0), i32)
declare ptr addrspace(11) @llvm.spv.resource.getpointer.p11.tspirv.VulkanBuffer_a0f32_12_1t(target("spirv.VulkanBuffer", [0 x float], 12, 1), i32)
