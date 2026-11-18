
%% Check Global Optimization Toolbox
clear; clc;

if license('test','GADS_Toolbox') && ...
        exist('ga','file') == 2
    disp('SUCCESS: GA appears to be available.');
else
    disp(['GA is not available or its license test failed. ' ...
          'We will check the installation or use another method.']);
end

ver
