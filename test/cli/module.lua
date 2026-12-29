return function(n)
    -- The module's main function may be collected before the first call.
    return n + 1
end
