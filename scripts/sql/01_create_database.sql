-- Creates the benchmark database on the persistent Managed Disks (data F:, log G:).
-- Tokens are substituted by scripts\vm\Initialize-SqlServer.ps1.
IF DB_ID(N'{{DbName}}') IS NOT NULL
BEGIN
    ALTER DATABASE [{{DbName}}] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [{{DbName}}];
END
GO
CREATE DATABASE [{{DbName}}]
ON PRIMARY (NAME = N'{{DbName}}_data', FILENAME = N'{{DataPath}}\{{DbName}}_data.mdf', SIZE = {{DataSizeMB}}MB, FILEGROWTH = {{GrowthMB}}MB)
LOG ON     (NAME = N'{{DbName}}_log',  FILENAME = N'{{LogPath}}\{{DbName}}_log.ldf',   SIZE = {{LogSizeMB}}MB,  FILEGROWTH = {{GrowthMB}}MB);
GO
ALTER DATABASE [{{DbName}}] SET RECOVERY SIMPLE;
ALTER DATABASE [{{DbName}}] SET AUTO_UPDATE_STATISTICS_ASYNC OFF;
ALTER DATABASE [{{DbName}}] SET PAGE_VERIFY CHECKSUM;
GO
