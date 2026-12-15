open Test_helpers

module Code = March_errors.Code
module Err = March_errors.Errors

let check_kernel_error text line source () =
  let result = typecheck source in
  let diagnostic =
    List.find_opt
      (fun (d : Err.diagnostic) ->
        d.code = Code.kernel_subset && d.span.start_line = line && contains text d.message)
      result.Err.diagnostics
  in
  Alcotest.(check bool) text true (Option.is_some diagnostic)

let scalar_kernel () =
  let result = typecheck {|mod Kernels do
  @[kernel]
  fn calculate(x : Float, y : Float) : Float do
    let product = x *. y
    product +. 1.0
  end
end|} in
  Alcotest.(check bool) "Float kernel is accepted" false (Err.has_errors result)

let () =
  Alcotest.run "GPU kernel subset"
    ["kernel", [
      Alcotest.test_case "scalar arithmetic and locals" `Quick scalar_kernel;
      Alcotest.test_case "reject heap bodies" `Quick
        (check_kernel_error "scalar expressions" 4 {|mod Kernels do
  @[kernel]
  fn bad(x : Float) : Float do
    let boxed = Some(x)
    x
  end
end|});
      Alcotest.test_case "reject calls, including recursion" `Quick
        (check_kernel_error "calls" 4 {|mod Kernels do
  @[kernel]
  fn bad(x : Float) : Float do
    bad(x)
  end
end|});
      Alcotest.test_case "reject closures" `Quick
        (check_kernel_error "scalar expressions" 4 {|mod Kernels do
  @[kernel]
  fn bad(x : Float) : Float do
    let closure = fn y -> x +. y
    x
  end
end|});
      Alcotest.test_case "reject calls to a shadowable operator helper" `Quick
        (check_kernel_error "calls" 5 {|mod Kernels do
  fn negate(x : Float) : Float do x end
  @[kernel]
  fn bad(x : Float) : Float do
    negate(x)
  end
end|});
      Alcotest.test_case "require an explicit scalar signature" `Quick
        (check_kernel_error "Float parameter" 3 {|mod Kernels do
  @[kernel]
  fn bad(x : Int) : Float do
    0.0
  end
end|});
      Alcotest.test_case "reject a shadowed Float type" `Quick
        (check_kernel_error "built-in Float" 4 {|mod Kernels do
  type Float = Box(Int)
  @[kernel]
  fn identity(x : Float) : Float do x end
end|});
      Alcotest.test_case "reject external references" `Quick
        (check_kernel_error "outside the kernel" 5 {|mod Kernels do
  let offset = 1.0
  @[kernel]
  fn bad(x : Float) : Float do
    x +. offset
  end
end|});
    ]]
