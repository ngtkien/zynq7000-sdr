function s = tern(cond, a, b)
%TERN  ternary helper for test printouts: tern(cond) -> 'PASS'/'FAIL',
% tern(cond, a, b) -> a if cond else b.
if nargin < 3, b = 'FAIL'; end
if nargin < 2, a = 'PASS'; end
if cond, s = a; else, s = b; end
end
