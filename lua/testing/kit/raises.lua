---@module 'testing.kit.raises'
---@brief B8: expect an error, in every dialect (docs/KIT.md).

---Call `fn(...)`; it must raise. Returns the error (as `fn` raised it) and books a passed check, or books a failed one
---(`expected an error, got none`) and returns nil. Built on `a.ask` of the open case, as `a.error`: a failed check
---inside `fn` raises there and counts as the error. Without a runner: `pcall`, and a missing error raises
---`FAIL expected an error`.
---@param fn function
---@param ... any
---@return any err
return function(fn, ...)
  if type(fn) ~= "function" then
    error("testing.kit: raises(fn, ...) takes a function", 2)
  end
  local a = require("testing.core.assert").host()
  local kit = require("testing.kit")
  local called, err
  if a and a.current() then
    called, err = a.ask(fn, ...)
  else
    called, err = pcall(fn, ...)
  end
  if called then
    kit.fail("expected an error, got none")
    return nil
  end
  kit.check(true, "an error as expected")
  return err
end
