-- SQL Agent job that wraps the synthetic EPR procedure. It exercises the "AgentJob" workload mode of
-- Start-BenchRun.ps1 exactly like the real EPR SQL Agent job would be exercised.
USE msdb;
GO
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = N'{{JobName}}')
    EXEC msdb.dbo.sp_delete_job @job_name = N'{{JobName}}', @delete_unused_schedule = 1;
GO
EXEC msdb.dbo.sp_add_job @job_name = N'{{JobName}}', @enabled = 1, @description = N'Synthetic EPR job (tempdb benchmark).';
EXEC msdb.dbo.sp_add_jobstep @job_name = N'{{JobName}}', @step_name = N'Run usp_EPR_Synthetic',
     @subsystem = N'TSQL', @database_name = N'{{DbName}}', @command = N'EXEC dbo.usp_EPR_Synthetic;',
     @on_success_action = 1, @on_fail_action = 2;
EXEC msdb.dbo.sp_add_jobserver @job_name = N'{{JobName}}', @server_name = N'(local)';
GO
