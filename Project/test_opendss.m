
%% Test MATLAB to OpenDSS connection
clear; clc;

try
    DSSObj = actxserver('OpenDSSEngine.DSS');
    startOK = DSSObj.Start(0);

    if startOK
        disp('SUCCESS: OpenDSS engine started.');
    else
        disp('ERROR: OpenDSS engine did not start.');
    end

    delete(DSSObj);

catch ME
    fprintf('OpenDSS connection failed:\n%s\n', ME.message);
end
