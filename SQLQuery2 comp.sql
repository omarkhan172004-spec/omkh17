--covering
IF NOT EXISTS (
  SELECT 1 FROM sys.indexes
  WHERE name = 'IX_Appointment_Provider_ApptStart'
    AND object_id = OBJECT_ID('care.Appointment')
)
BEGIN
  CREATE NONCLUSTERED INDEX IX_Appointment_Provider_ApptStart
  ON care.Appointment (ProviderID, ApptStart)
  INCLUDE (AppointmentID, PatientID, Status);
END
GO

DECLARE @ProviderID INT = 12;
DECLARE @StartDate  DATETIME2(0) = '2026-02-01';
DECLARE @EndDate    DATETIME2(0) = '2026-03-01';

;WITH Appt AS (
  SELECT
      a.AppointmentID,
      a.PatientID,
      a.ProviderID,
      a.ApptStart,
      a.Status,
      LEAD(a.ApptStart) OVER (PARTITION BY a.ProviderID ORDER BY a.ApptStart) AS NextApptStart
  FROM care.Appointment a
  WHERE a.ProviderID = @ProviderID
    AND a.ApptStart >= @StartDate
    AND a.ApptStart <  @EndDate
),
Flags AS (
  SELECT
      AppointmentID,
      PatientID,
      ProviderID,
      ApptStart,
      Status,
      NextApptStart,
      CASE
        WHEN NextApptStart IS NOT NULL
         AND DATEADD(MINUTE, 30, ApptStart) > NextApptStart
        THEN 1 ELSE 0
      END AS IsOverlap
  FROM Appt
)
SELECT *
FROM Flags
ORDER BY ApptStart;
GO

--SP
IF NOT EXISTS (
  SELECT 1 FROM sys.indexes
  WHERE name = 'IX_Encounter_AppointmentID'
    AND object_id = OBJECT_ID('care.Encounter')
)
BEGIN
  CREATE NONCLUSTERED INDEX IX_Encounter_AppointmentID
  ON care.Encounter (AppointmentID)
  INCLUDE (EncounterID, PatientID, ProviderID, EncounterStart);
END
GO

CREATE OR ALTER PROCEDURE care.uspCheckInPatient_Advanced
  @AppointmentID INT
AS
BEGIN
  SET NOCOUNT ON;
  SET XACT_ABORT ON;

  BEGIN TRY
    BEGIN TRAN;

    UPDATE a
      SET Status = 'CheckedIn'
    FROM care.Appointment a WITH (UPDLOCK, ROWLOCK)
    WHERE a.AppointmentID = @AppointmentID;

    IF @@ROWCOUNT = 0
      THROW 51000, 'Appointment not found.', 1;

    IF NOT EXISTS (
      SELECT 1
      FROM care.Encounter e WITH (UPDLOCK, HOLDLOCK)
      WHERE e.AppointmentID = @AppointmentID
    )
    BEGIN
      INSERT INTO care.Encounter (AppointmentID, PatientID, ProviderID, EncounterStart, VisitType)
      SELECT a.AppointmentID, a.PatientID, a.ProviderID, SYSDATETIME(), 'Office'
      FROM care.Appointment a
      WHERE a.AppointmentID = @AppointmentID;
    END

    COMMIT;
  END TRY
  BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK;
    THROW;
  END CATCH
END
GO

--dy, sp
CREATE OR ALTER PROCEDURE care.uspSearchAppointments
  @Status     NVARCHAR(30) = NULL,
  @ProviderID INT = NULL,
  @PatientID  INT = NULL,
  @StartDate  DATETIME2(0) = NULL,
  @EndDate    DATETIME2(0) = NULL
AS
BEGIN
  SET NOCOUNT ON;

  DECLARE @sql NVARCHAR(MAX) =
N'SELECT a.AppointmentID, a.PatientID, a.ProviderID, a.ApptStart, a.Status
  FROM care.Appointment a
  WHERE 1=1';

  DECLARE @params NVARCHAR(MAX) =
N'@Status NVARCHAR(30), @ProviderID INT, @PatientID INT, @StartDate DATETIME2(0), @EndDate DATETIME2(0)';

  IF @Status IS NOT NULL
    SET @sql += N' AND a.Status = @Status';

  IF @ProviderID IS NOT NULL
    SET @sql += N' AND a.ProviderID = @ProviderID';

  IF @PatientID IS NOT NULL
    SET @sql += N' AND a.PatientID = @PatientID';

  IF @StartDate IS NOT NULL
    SET @sql += N' AND a.ApptStart >= @StartDate';

  IF @EndDate IS NOT NULL
    SET @sql += N' AND a.ApptStart < @EndDate';

  SET @sql += N' ORDER BY a.ApptStart;';

  EXEC sp_executesql
    @sql,
    @params,
    @Status=@Status, @ProviderID=@ProviderID, @PatientID=@PatientID, @StartDate=@StartDate, @EndDate=@EndDate;
END
GO

CREATE OR ALTER PROCEDURE care.uspCloseEncounterIfComplete
  @EncounterID INT
AS
BEGIN
  SET NOCOUNT ON;
  SET XACT_ABORT ON;
  SET TRANSACTION ISOLATION LEVEL SERIALIZABLE;

  BEGIN TRY
    BEGIN TRAN;

    IF NOT EXISTS (SELECT 1 FROM care.Encounter WITH (UPDLOCK, HOLDLOCK) WHERE EncounterID = @EncounterID)
      THROW 51001, 'Encounter not found.', 1;

    ;WITH LabAgg AS (
      SELECT
          lo.EncounterID,
          COUNT(*) AS OrdersTotal,
          SUM(CASE WHEN lr.LabResultID IS NOT NULL THEN 1 ELSE 0 END) AS ResultsReturned
      FROM care.LabOrder lo
      LEFT JOIN care.LabResult lr
        ON lr.LabOrderID = lo.LabOrderID
      WHERE lo.EncounterID = @EncounterID
      GROUP BY lo.EncounterID
    )
    UPDATE e
      SET VisitType = 'Closed'
    FROM care.Encounter e
    INNER JOIN LabAgg la
      ON la.EncounterID = e.EncounterID
    WHERE la.OrdersTotal = la.ResultsReturned;

    COMMIT;
  END TRY
  BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK;
    THROW;
  END CATCH
END
GO